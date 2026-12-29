import Foundation
import MeowContracts
import MeowJSON

/// Explicit file-transfer value; diagnostics never reveal credentials.
public struct MusicAccountTransferEntry: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let platform: MusicAccountPlatform
    public let userID: String
    public let credentials: [String: String]
    public init(platform: MusicAccountPlatform, userID: String, credentials: [String: String]) {
        self.platform = platform; self.userID = userID; self.credentials = credentials
    }
    public var description: String { "MusicAccountTransferEntry(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["value": "<redacted>"]) }
}

public enum MusicAccountTransfer {
    public static func decode(_ data: Data) throws -> [MusicAccountTransferEntry] {
        try entries(JSONObject.decodeValue(data))
    }
    public static func encode(_ entries: [MusicAccountTransferEntry]) throws -> Data {
        try JSONEncoder().encode(value(entries))
    }
    public static func decodeDocument(_ data: Data) throws -> [MusicAccountTransferEntry] {
        guard let root = try JSONObject.decodeValue(data) as? JSONObject.Fields,
              root["format"] as? String == "meowfilm.music-accounts",
              let version = root["version"] as? JSONNumber, version.exactDouble == 1,
              let accounts = root["accounts"] else { throw MusicAccountTransferError.invalidFile }
        return try entries(accounts)
    }
    public static func encodeDocument(_ entries: [MusicAccountTransferEntry]) throws -> Data {
        try JSONEncoder().encode(JSONValue.object([
            "format": .string("meowfilm.music-accounts"), "version": .number(1), "accounts": try value(entries)
        ]))
    }
    private static func entries(_ value: Any) throws -> [MusicAccountTransferEntry] {
        guard let rows = value as? [Any] else { throw MusicAccountTransferError.invalidFile }
        var seen = Set<MusicAccountPlatform>()
        return try rows.map { item in
            guard let row = item as? JSONObject.Fields, let name = row["platform"] as? String,
                  let platform = MusicAccountPlatform(rawValue: name), seen.insert(platform).inserted,
                  let userID = row["userId"] as? String,
                  let input = row["credentials"] as? JSONObject.Fields else { throw MusicAccountTransferError.invalidFile }
            var fields: [String: String] = [:]
            for (key, value) in input where consumed(platform: platform, key: key) {
                guard let text = value as? String else { throw MusicAccountTransferError.invalidFile }
                fields[key] = text
            }
            let entry = MusicAccountTransferEntry(platform: platform, userID: userID,
                credentials: fields)
            return entry
        }
    }
    private static func value(_ entries: [MusicAccountTransferEntry]) throws -> JSONValue {
        var seen = Set<MusicAccountPlatform>()
        return .array(try entries.map { entry in
            guard seen.insert(entry.platform).inserted else { throw MusicAccountTransferError.invalidFile }
            let fields = try canonical(entry.credentials, platform: entry.platform)
            return .object(["platform": .string(entry.platform.rawValue), "userId": .string(entry.userID),
                            "credentials": .object(fields.mapValues(JSONValue.string))])
        })
    }

    private static let allowed: [MusicAccountPlatform: Set<String>] = [
        .netease: ["MUSIC_U", "MUSIC_A", "__csrf", "JSESSIONID", "NMTID", "deviceId", "_ntes_nuid", "_ntes_nnid", "WNMCID"],
        .qq: ["musicid", "str_musicid", "musickey", "openid", "refresh_token", "access_token", "unionid", "refresh_key",
              "encrypt_uin", "expired_at", "musickey_create_time", "key_expires_in", "login_type"],
        .kugou: ["userid", "token", "t1", "vip_type", "vip_token", "KUGOU_API_GUID", "KUGOU_API_MID", "KUGOU_API_DEV",
                 "KUGOU_API_MAC", "dfid"]
    ]
    private static let qqAliases: [String: String] = [
        "strMusicid": "str_musicid",
        "refreshToken": "refresh_token",
        "accessToken": "access_token",
        "refreshKey": "refresh_key",
        "expiredAt": "expired_at",
        "musickeyCreateTime": "musickey_create_time",
        "keyExpiresIn": "key_expires_in",
        "loginType": "login_type",
        "encryptUin": "encrypt_uin"
    ]

    private static func consumed(platform: MusicAccountPlatform, key: String) -> Bool {
        allowed[platform]!.contains(key) || (platform == .qq && qqAliases[key] != nil)
    }

    private static func canonical(_ fields: [String: String], platform: MusicAccountPlatform) throws -> [String: String] {
        var result = fields.filter { consumed(platform: platform, key: $0.key) }
        if platform == .qq {
            for (alias, key) in qqAliases {
                if let value = result.removeValue(forKey: alias) {
                    guard result[key] == nil || result[key] == value else { throw MusicAccountTransferError.invalidFile }
                    result[key] = value
                }
            }
        }
        return result
    }

    static func credential(_ row: MusicAccountTransferEntry) throws -> AccountCredential {
        let fields = try canonical(row.credentials, platform: row.platform)
        guard !row.userID.isEmpty, row.userID.utf8.count <= 128,
              row.userID.utf8.allSatisfy({ $0 >= 33 && $0 <= 126 }),
              fields.allSatisfy({ key, value in
                  value.utf8.allSatisfy { $0 >= 33 && $0 <= 126 && ![34, 59, 92].contains($0) &&
                      ($0 != 44 || key == "_ntes_nnid") }
              }) else { throw MusicAccountTransferError.invalidFile }
        switch row.platform {
        case .netease:
            guard fields["MUSIC_U"]?.isEmpty == false else { throw MusicAccountTransferError.invalidFile }
        case .qq:
            guard (fields["musicid"] ?? fields["str_musicid"]) == row.userID,
                  fields["musicid"] == nil || fields["musicid"] == row.userID,
                  fields["str_musicid"] == nil || fields["str_musicid"] == row.userID,
                  fields["musickey"]?.isEmpty == false else { throw MusicAccountTransferError.invalidFile }
        case .kugou:
            guard fields["userid"] == row.userID,
                  fields["token"]?.isEmpty == false else { throw MusicAccountTransferError.invalidFile }
        }
        let cookie = fields.keys.sorted().map { $0 + "=" + fields[$0]! }.joined(separator: "; ")
        do { return try AccountCredential(siteKey: row.platform.rawValue, userID: row.userID, cookie: cookie) }
        catch { throw MusicAccountTransferError.invalidFile }
    }

    static func entry(_ credential: AccountCredential, platform: MusicAccountPlatform) throws -> MusicAccountTransferEntry {
        guard credential.siteKey == platform.rawValue else { throw MusicServiceError.invalidResponse }
        let cookie = credential.cookie
        var fields: [String: String] = [:]
        for item in cookie.split(separator: ";") {
            guard let at = item.firstIndex(of: "=") else { throw MusicServiceError.invalidResponse }
            let name = item[..<at].trimmingCharacters(in: .whitespaces)
            if consumed(platform: platform, key: name) {
                fields[name] = item[item.index(after: at)...].trimmingCharacters(in: .whitespaces)
            }
        }
        let result = MusicAccountTransferEntry(platform: platform, userID: credential.userID,
                                               credentials: try canonical(fields, platform: platform))
        _ = try self.credential(result)
        return result
    }
}

public actor MusicAccountTransferService {
    private let sessions: MusicAccountSessionService
    public init(sessions: MusicAccountSessionService) { self.sessions = sessions }

    public func exportTransferEntries() async throws -> [MusicAccountTransferEntry] {
        var entries: [MusicAccountTransferEntry] = []
        for platform in MusicAccountPlatform.allCases {
            if let credential = try await sessions.snapshot(platform: platform).credential {
                entries.append(try MusicAccountTransfer.entry(credential, platform: platform))
            }
        }
        return entries
    }
    public func importOfflineTransferEntries(_ entries: [MusicAccountTransferEntry]) async throws {
        // Codec owns validation for both whole-app and standalone imports.
        let entries = try MusicAccountTransfer.decode(MusicAccountTransfer.encode(entries))
        for platform in MusicAccountPlatform.allCases where entries.contains(where: { $0.platform == platform }) {
            guard let entry = entries.first(where: { $0.platform == platform }) else { continue }
            let credential: AccountCredential
            do { credential = try MusicAccountTransfer.credential(entry) }
            catch { continue }
            let baseline = try await sessions.snapshot(platform: platform)
            let isUnchanged: Bool
            if let old = baseline.credential {
                let normalize: (String) -> String = { $0.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.sorted().joined(separator: ";") }
                isUnchanged = old.userID == credential.userID && normalize(old.cookie) == normalize(credential.cookie)
            } else { isUnchanged = false }
            if isUnchanged { continue }
            _ = try await sessions.replace(platform: platform, credential: credential,
                profile: .init(nickname: ""), validatedAt: nil, expected: baseline)
        }
    }
    public func exportAccountDocument() async throws -> Data {
        try MusicAccountTransfer.encodeDocument(await exportTransferEntries())
    }
    public func prepareAccountImport(_ data: Data) async throws -> MusicAccountImportPlan {
        let entries = try MusicAccountTransfer.decodeDocument(data)
        var baselines: [MusicAccountPlatform: MusicAccountSnapshot] = [:]
        for entry in entries { baselines[entry.platform] = try await sessions.snapshot(platform: entry.platform) }
        return .init(conflicts: entries.compactMap { baselines[$0.platform]?.credential == nil ? nil : $0.platform },
                     entries: entries, baselines: baselines)
    }
    public func executeAccountImport(_ plan: MusicAccountImportPlan, resolution: MusicAccountConflictResolution) async throws -> MusicAccountImportReceipt {
        if resolution == .cancel { return .init(imported: [], skipped: [], cancelled: true) }
        var imported: [MusicAccountPlatform] = [], skipped: [MusicAccountPlatform] = [], failed: [MusicAccountPlatform] = [], publishWarnings: [MusicAccountPlatform] = []
        for entry in plan.entries {
            if resolution == .skip, plan.conflicts.contains(entry.platform) { skipped.append(entry.platform); continue }
            do {
                let baseline = plan.baselines[entry.platform]!
                try await sessions.check(baseline)
                let verified = try await sessions.verify(MusicAccountTransfer.credential(entry), platform: entry.platform)
                guard verified.credential.userID == entry.userID else { throw MusicServiceError.invalidResponse }
                let committed = try await sessions.replaceWithReceipt(platform: entry.platform, credential: verified.credential,
                    profile: verified.profile, validatedAt: Date(), expected: baseline)
                imported.append(entry.platform)
                if !committed.runtimePublished { publishWarnings.append(entry.platform) }
            } catch { failed.append(entry.platform) }
        }
        return .init(imported: imported, skipped: skipped, cancelled: false, failed: failed, publishWarnings: publishWarnings)
    }
}

extension MusicAccountTransferService {
    public func exportTransferJSON() async throws -> Any {
        let entries = try await exportTransferEntries()
        let byPlatform = Dictionary(uniqueKeysWithValues: entries.map { ($0.platform, $0) })
        let rows: [JSONValue] = try MusicAccountPlatform.allCases.map { platform in
            guard let entry = byPlatform[platform] else {
                return .object(["platform": .string(platform.rawValue), "userId": .null, "credentials": .null])
            }
            let credential = try MusicAccountTransfer.credential(entry)
            let fields = try MusicAccountTransfer.entry(credential, platform: platform).credentials
            return .object(["platform": .string(platform.rawValue), "userId": .string(entry.userID),
                            "credentials": .object(fields.mapValues(JSONValue.string))])
        }
        return try JSONObject.decodeValue(JSONEncoder().encode(JSONValue.array(rows)))
    }
    public func importOfflineTransferJSON(_ value: Any) async throws -> SettingsTransferGroupResult {
        guard let rows = value as? [Any] else { return SettingsTransferGroupResult(domain: "music", group: "accounts", unadopted: 1) }
        var seen = Set<MusicAccountPlatform>()
        var entries: [MusicAccountTransferEntry] = []
        var unadopted = 0
        for item in rows {
            guard let row = item as? JSONObject.Fields, let name = row["platform"] as? String,
                  let platform = MusicAccountPlatform(rawValue: name), seen.insert(platform).inserted,
                  let user = row["userId"], let credentials = row["credentials"] else { unadopted += 1; continue }
            let userID = user as? String
            let fields = credentials as? JSONObject.Fields
            let emptyIdentity = user is NSNull || userID == ""
            let emptyCredentials = credentials is NSNull || fields?.count == 0
            if emptyIdentity || emptyCredentials {
                guard emptyIdentity && emptyCredentials else { unadopted += 1; continue }
                continue
            }
            guard userID != nil, fields != nil else { unadopted += 1; continue }
            do { entries += try MusicAccountTransfer.decode(JSONObject.encode([row])) }
            catch { unadopted += 1 }
        }
        var applied = 0, unchanged = 0
        for platform in MusicAccountPlatform.allCases where seen.contains(platform) {
            do {
                guard let entry = entries.first(where: { $0.platform == platform }) else { continue }
                let credential = try MusicAccountTransfer.credential(entry)
                let baseline = try await sessions.snapshot(platform: platform)
                let isUnchanged: Bool
                if let old = baseline.credential {
                    let normalize: (String) -> String = { $0.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }.sorted().joined(separator: ";") }
                    isUnchanged = old.userID == credential.userID && normalize(old.cookie) == normalize(credential.cookie)
                } else { isUnchanged = false }
                if isUnchanged { unchanged += 1; continue }
                _ = try await sessions.replace(platform: platform, credential: credential,
                    profile: .init(nickname: ""), validatedAt: nil, expected: baseline)
                applied += 1
            } catch {
                unadopted += 1
            }
        }
        return SettingsTransferGroupResult(domain: "music", group: "accounts", applied: applied,
            unchanged: unchanged, unadopted: unadopted, touched: applied > 0)
    }
}
