import CryptoKit
import Foundation
import MeowJSON
import MeowStorage
import Security

struct CloudSyncTransferDraft: Sendable {
    let providerKind: String
    let mode: String
    let endpoint: String
    let basePath: String
    let username: String
    let password: String
    let serverUsername: String
    let serverPassword: String
    let credentialsHidden: Bool
    let musicSyncMode: String
    let novelFollowServer: Bool
}

enum CloudSyncTransferValidation {
    case valid(CloudSyncTransferDraft)
    case invalid(reason: String)
}

enum CloudSyncSettingsTransfer {
    private static let packagePrefix = "meowfilm-sync-v1:"
    private static let packageAAD = Data("meowfilm-sync-v1".utf8)
    private static let kdfInfo = Data("meowfilm-sync-webdav-connect-v1".utf8)
    private static let kdfIKM = SymmetricKey(data: Data("meowfilm.sync.connect.webdav.v1.aes256gcm".utf8))

    private struct Profile: Sendable {
        let provider: String, mode: String, endpoint: String, basePath: String
        let username: String, password: String, serverUsername: String, serverPassword: String
        let credentialsHidden: Bool, musicSyncMode: String, novelFollowServer: Bool
    }

    static func exportCloudSyncFields(database: SQLiteDatabase) async throws -> [String: Any]? {
        guard let profile = try await database.read({ db in
            try db.queryOne("SELECT provider_kind, mode, endpoint, base_path, username, password, server_username, server_password, credentials_hidden, music_sync_mode, novel_follow_server FROM sync_profile WHERE singleton = 1") { row in
                Profile(provider: try row.text(0), mode: try row.text(1), endpoint: try row.text(2), basePath: try row.text(3),
                        username: try row.text(4), password: try row.text(5), serverUsername: try row.text(6),
                        serverPassword: try row.text(7), credentialsHidden: try row.bool(8), musicSyncMode: try row.text(9),
                        novelFollowServer: try row.bool(10))
            }
        }), !profile.endpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
              !profile.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
              !profile.serverUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        if profile.provider == "webdav", profile.mode == "server", profile.credentialsHidden {
            let endpoint = try normalizeEndpoint(profile.endpoint)
            let basePath = try normalizeRemotePath(profile.basePath)
            let serverUsername = profile.serverUsername.trimmingCharacters(in: .whitespacesAndNewlines)
            let payloadText = "{\"format\":\"meowfilm.sync.connect\",\"version\":1,\"provider\":\"webdav\",\"mode\":\"server\",\"endpoint\":\(try jsonString(endpoint)),\"basePath\":\(try jsonString(basePath)),\"webdavUsername\":\(try jsonString(profile.username)),\"webdavPassword\":\(try jsonString(profile.password)),\"serverUsername\":\(try jsonString(serverUsername)),\"serverPassword\":\(try jsonString(profile.serverPassword)),\"presets\":{\"musicSyncMode\":\(try jsonString(profile.musicSyncMode)),\"novelFollowServer\":\(profile.novelFollowServer ? "true" : "false")}}"
            let plaintext = Data(payloadText.utf8)
            let salt = try Self.randomData(count: 16)
            let nonce = try AES.GCM.Nonce(data: Self.randomData(count: 12))
            let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: kdfIKM, salt: salt, info: kdfInfo, outputByteCount: 32)
            let sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: packageAAD)
            var packed = Data(salt)
            packed.append(contentsOf: nonce)
            packed.append(sealed.tag)
            packed.append(sealed.ciphertext)
            return ["providerKind": "webdav", "mode": "server", "credentialsHidden": true,
                    "encryptedPackage": packagePrefix + packed.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: ""),
                    "musicSyncMode": profile.musicSyncMode, "novelFollowServer": profile.novelFollowServer]
        }
        let endpoint = try normalizeEndpoint(profile.endpoint)
        let basePath: String
        if profile.provider == "http" { basePath = "" } else { basePath = try normalizeRemotePath(profile.basePath) }
        return ["providerKind": profile.provider, "mode": profile.mode,
                "endpoint": endpoint,
                "basePath": basePath,
                "username": profile.username.trimmingCharacters(in: .whitespacesAndNewlines), "password": profile.password,
                "serverUsername": profile.provider == "webdav" && profile.mode == "server" ? profile.serverUsername : "",
                "serverPassword": profile.provider == "webdav" && profile.mode == "server" ? profile.serverPassword : "",
                "credentialsHidden": false, "musicSyncMode": profile.musicSyncMode,
                "novelFollowServer": profile.novelFollowServer]
    }

    static func validateAndDecode(_ fields: JSONObject.Fields) -> CloudSyncTransferValidation {
        do {
            guard let provider = fields.string("providerKind"), ["http", "openlist", "webdav"].contains(provider),
                  let mode = fields.string("mode"), ["single", "server"].contains(mode),
                  let hidden = fields.bool("credentialsHidden"),
                  let syncMode = fields.string("musicSyncMode"), ["server", "shared"].contains(syncMode),
                  let follow = fields.bool("novelFollowServer") else { throw ValidationError.invalid("fields") }
            if hidden {
                guard provider == "webdav", mode == "server", let package = fields.string("encryptedPackage") else { throw ValidationError.invalid("credentialsHidden") }
                let decoded = try decryptPackage(package)
                return .valid(CloudSyncTransferDraft(providerKind: "webdav", mode: "server", endpoint: decoded.endpoint,
                    basePath: decoded.basePath, username: decoded.webdavUsername, password: decoded.webdavPassword,
                    serverUsername: decoded.serverUsername, serverPassword: decoded.serverPassword, credentialsHidden: true,
                    musicSyncMode: syncMode, novelFollowServer: follow))
            }
            guard let endpoint = fields.string("endpoint"), let username = fields.string("username"),
                  let password = fields.string("password") else { throw ValidationError.invalid("credentials") }
            let normalizedEndpoint = try normalizeEndpoint(endpoint)
            let basePath = provider == "http" ? "" : try normalizeRemotePath(fields.string("basePath") ?? "/")
            if !(provider == "webdav" && mode == "server"), username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw ValidationError.invalid("username")
            }
            let serverUsername = provider == "webdav" && mode == "server" ? (fields.string("serverUsername") ?? "") : ""
            let serverPassword = provider == "webdav" && mode == "server" ? (fields.string("serverPassword") ?? "") : ""
            if provider == "webdav" && mode == "server" && serverUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw ValidationError.invalid("serverUsername") }
            return .valid(CloudSyncTransferDraft(providerKind: provider, mode: mode, endpoint: normalizedEndpoint,
                basePath: basePath, username: username.trimmingCharacters(in: .whitespacesAndNewlines), password: password,
                serverUsername: serverUsername.trimmingCharacters(in: .whitespacesAndNewlines), serverPassword: serverPassword,
                credentialsHidden: false, musicSyncMode: syncMode, novelFollowServer: follow))
        } catch { return .invalid(reason: String(describing: error)) }
    }

    static func applyDraft(_ draft: CloudSyncTransferDraft, database: SQLiteDatabase) async throws {
        let generatedDeviceID = "ios-" + UUID().uuidString.lowercased()
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        try await database.transaction { db in
            try db.execute("INSERT INTO sync_profile(singleton, enabled, provider_kind, mode, endpoint, base_path, username, password, cached_token, server_username, server_password, server_role, credentials_hidden, music_sync_mode, novel_follow_server, device_id, last_server_seq, migration_paused, migration_status_text, last_synced_at_ms, updated_at_ms) VALUES(1, 0, ?, ?, ?, ?, ?, ?, '', ?, ?, 'none', ?, ?, ?, ?, 0, 0, '', 0, ?) ON CONFLICT(singleton) DO UPDATE SET enabled=0, provider_kind=excluded.provider_kind, mode=excluded.mode, endpoint=excluded.endpoint, base_path=excluded.base_path, username=excluded.username, password=excluded.password, cached_token='', server_username=excluded.server_username, server_password=excluded.server_password, server_role='none', credentials_hidden=excluded.credentials_hidden, music_sync_mode=excluded.music_sync_mode, novel_follow_server=excluded.novel_follow_server, device_id=CASE WHEN length(trim(sync_profile.device_id)) > 0 THEN sync_profile.device_id ELSE excluded.device_id END, last_server_seq=0, migration_paused=0, migration_status_text='', last_synced_at_ms=0, updated_at_ms=excluded.updated_at_ms",
                            [.text(draft.providerKind), .text(draft.mode), .text(draft.endpoint), .text(draft.basePath), .text(draft.username), .text(draft.password), .text(draft.serverUsername), .text(draft.serverPassword), .bool(draft.credentialsHidden), .text(draft.musicSyncMode), .bool(draft.novelFollowServer), .text(generatedDeviceID), .integer(now)])
            try db.execute("DELETE FROM sync_outbox_events")
            try db.execute("DELETE FROM sync_peer_cursors")
            try db.execute("DELETE FROM sync_domain_cursors")
            try db.execute("DELETE FROM sync_tombstones")
        }
    }

    private struct WebDAVPackage {
        let endpoint, basePath, webdavUsername, webdavPassword, serverUsername, serverPassword: String
    }
    private enum ValidationError: Error { case invalid(String) }

    private static func decryptPackage(_ package: String) throws -> WebDAVPackage {
        guard package.hasPrefix(packagePrefix) else { throw ValidationError.invalid("encryptedPackage") }
        let encoded = String(package.dropFirst(packagePrefix.count))
        guard !encoded.isEmpty, encoded.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
              let packed = Data(base64URL: encoded), packed.count > 44 else { throw ValidationError.invalid("encryptedPackage") }
        let salt = packed.prefix(16), nonceData = packed.dropFirst(16).prefix(12), tag = packed.dropFirst(28).prefix(16), ciphertext = packed.dropFirst(44)
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: kdfIKM, salt: Data(salt), info: kdfInfo, outputByteCount: 32)
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: Data(nonceData)), ciphertext: Data(ciphertext), tag: Data(tag))
        let decoded = try JSONObject.decodeValue(AES.GCM.open(box, using: key, authenticating: packageAAD)) as? JSONObject.Fields
        guard let decoded, decoded.string("format") == "meowfilm.sync.connect", decoded.int("version") == 1,
              decoded.string("provider") == "webdav", decoded.string("mode") == "server",
              let endpoint = decoded.string("endpoint"), let basePath = decoded.string("basePath"),
              let webdavUsername = decoded.string("webdavUsername"), let webdavPassword = decoded.string("webdavPassword"),
              let serverUsername = decoded.string("serverUsername"), !serverUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let serverPassword = decoded.string("serverPassword"), decoded.fields("presets") != nil else { throw ValidationError.invalid("package") }
        return WebDAVPackage(endpoint: try normalizeEndpoint(endpoint), basePath: try normalizeRemotePath(basePath), webdavUsername: webdavUsername,
                             webdavPassword: webdavPassword, serverUsername: serverUsername.trimmingCharacters(in: .whitespacesAndNewlines), serverPassword: serverPassword)
    }

    private static func normalizeEndpoint(_ raw: String) throws -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: text), let scheme = components.scheme?.lowercased(),
              ["http", "https"].contains(scheme), components.host != nil, components.user == nil, components.password == nil else {
            throw ValidationError.invalid("endpoint")
        }
        components.scheme = scheme
        components.host = components.host?.lowercased()
        if (scheme == "http" && components.port == 80) || (scheme == "https" && components.port == 443) { components.port = nil }
        components.query = nil
        components.fragment = nil
        var result = components.string ?? ""
        while result.hasSuffix("/") { result.removeLast() }
        guard !result.isEmpty else { throw ValidationError.invalid("endpoint") }
        return result
    }

    private static func normalizeRemotePath(_ raw: String) throws -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\\", with: "/")
        guard !text.contains("\0") else { throw ValidationError.invalid("basePath") }
        let parts = text.split(separator: "/").map(String.init)
        guard parts.allSatisfy({ $0 != "." && $0 != ".." }) else { throw ValidationError.invalid("basePath") }
        return "/" + parts.joined(separator: "/")
    }

    private static func jsonString(_ value: String) throws -> String {
        var output = "\""
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0x22: output += "\\\""
            case 0x5c: output += "\\\\"
            case 0x08: output += "\\b"
            case 0x09: output += "\\t"
            case 0x0a: output += "\\n"
            case 0x0c: output += "\\f"
            case 0x0d: output += "\\r"
            case 0...0x1f: output += String(format: "\\u%04x", scalar.value)
            default: output.unicodeScalars.append(scalar)
            }
        }
        output += "\""
        return output
    }

    private static func randomData(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        guard SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess else {
            throw ValidationError.invalid("random")
        }
        return Data(bytes)
    }
}

private extension Data {
    init?(base64URL: String) {
        var value = base64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = (4 - value.count % 4) % 4
        value += String(repeating: "=", count: padding)
        self.init(base64Encoded: value)
    }
}
