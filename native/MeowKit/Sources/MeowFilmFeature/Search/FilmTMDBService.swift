import Foundation
import MeowContracts
import MeowJSON
import MeowRuntime

public enum FilmMetadataSettingsError: Error, LocalizedError, Equatable, Sendable {
    case invalidEndpoint
    case invalidValue

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: return "地址格式无效，须为有效的 http/https 地址"
        case .invalidValue: return "数据源配置项格式无效"
        }
    }
}

/// Native settings are independent of the borrowed runtime. Metadata image
/// reads still use the runtime's upstream owner.
public struct FilmTMDBService: Sendable {
    private let settingsRepository: FilmSettingsRepository
    private let connection: @Sendable () async throws -> RuntimeHTTPClient

    public init(settingsRepository: FilmSettingsRepository,
                connection: @escaping @Sendable () async throws -> RuntimeHTTPClient) {
        self.settingsRepository = settingsRepository
        self.connection = connection
    }

    public func settings() async throws -> FilmTMDBSettings {
        try Task.checkCancellation()
        let record = try await settingsRepository.readTMDB().value ?? .defaults
        try Task.checkCancellation()
        return record
    }
    public func updateSettings(_ patch: RuntimeObject) async throws -> FilmTMDBSettings {
        try Task.checkCancellation()
        let saved = try await settingsRepository.updateTMDB { current in
            var record = current ?? .defaults
            if let v = patch["apiBase"] {
                let text = try FilmMetadataSettingsNormalizer.text(v)
                record.apiBase = try FilmMetadataSettingsNormalizer.endpoint(
                    text.isEmpty ? FilmTMDBSettings.defaults.apiBase : text, proxy: false)
            }
            if let v = patch["imageBase"] {
                let text = try FilmMetadataSettingsNormalizer.text(v)
                record.imageBase = try FilmMetadataSettingsNormalizer.endpoint(
                    text.isEmpty ? FilmTMDBSettings.defaults.imageBase : text, proxy: false)
            }
            if let v = patch["apiKey"] {
                record.apiKey = FilmMetadataSettingsNormalizer.trim(try FilmMetadataSettingsNormalizer.text(v))
            }
            if let v = patch["accessToken"] {
                record.accessToken = FilmMetadataSettingsNormalizer.trim(try FilmMetadataSettingsNormalizer.text(v))
            }
            if let v = patch["language"] {
                record.language = FilmMetadataSettingsNormalizer.trim(try FilmMetadataSettingsNormalizer.text(v))
            }
            if let v = patch["region"] {
                record.region = FilmMetadataSettingsNormalizer.trim(try FilmMetadataSettingsNormalizer.text(v))
            }
            if let v = patch["includeAdult"] {
                guard case .bool(let flag) = v else { throw FilmMetadataSettingsError.invalidValue }
                record.includeAdult = flag
            }
            return record
        }
        return saved.value
    }
    public func imageURL(path: String) -> URL? { RuntimeHTTPClient.metadataImageURL(path) }
    public func readImage(_ reference: URL) async throws -> Data {
        let client = try await connection()
        return try await client.readMetadataImage(reference)
    }
}

/// Settings validation and endpoint normalization only; no upstream request or runtime lookup.
enum FilmMetadataSettingsNormalizer {
    static func text(_ value: RuntimeValue) throws -> String {
        guard let text = value.filmText,
              !text.unicodeScalars.contains(where: { $0.value <= 0x1f || $0.value == 0x7f }) else {
            throw FilmMetadataSettingsError.invalidValue
        }
        return text
    }

    static func trim(_ value: String) -> String {
        FilmInputWhitespace.trim(value)
    }

    static func endpoint(_ text: String, proxy: Bool) throws -> String {
        if proxy && text.isEmpty { return "" }
        let invalid = FilmMetadataSettingsError.invalidEndpoint
        guard text.lowercased().hasPrefix("http://") || text.lowercased().hasPrefix("https://"),
              !text.unicodeScalars.contains(where: { $0.properties.isWhitespace || $0.value == 0xfeff }),
              !text.contains("\\"), !text.contains("#"), proxy || !text.contains("?") else { throw invalid }
        let slots = ["{url}", "{encodedUrl}"].reduce(0) { $0 + text.components(separatedBy: $1).count - 1 }
        guard slots <= (proxy ? 1 : 0) else { throw invalid }
        let substituted = text.replacingOccurrences(of: "{url}", with: "https%3A%2F%2Fexample.invalid%2F")
            .replacingOccurrences(of: "{encodedUrl}", with: "https%3A%2F%2Fexample.invalid%2F")
        guard !substituted.contains("{"), !substituted.contains("}"),
              var url = URLComponents(string: substituted),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty, let parsed = url.url, parsed.host?.isEmpty == false,
              url.port.map({ (0...65535).contains($0) }) ?? true else { throw invalid }
        if slots > 0 {
            let authority = text.components(separatedBy: "://")[1].prefix { $0 != "/" && $0 != "?" }
            guard !authority.isEmpty, !authority.contains("{"), !authority.contains("}") else { throw invalid }
        }
        if proxy { return scheme + text[text.firstIndex(of: ":")!...] }
        url.scheme = scheme; url.host = host.lowercased()
        if scheme == "https" && url.port == 443 || scheme == "http" && url.port == 80 { url.port = nil }
        guard let canonical = url.url?.standardized.absoluteString else { throw invalid }
        return String(canonical.reversed().drop(while: { $0 == "/" }).reversed())
    }
}

extension FilmTMDBService {
    public func exportTransferFields() async throws -> [String: Any] {
        let value = try await settings()
        return ["apiBase": value.apiBase, "imageBase": value.imageBase, "apiKey": value.apiKey, "accessToken": value.accessToken, "language": value.language, "region": value.region, "includeAdult": value.includeAdult]
    }
    public func importTransferFields(_ fields: JSONObject.Fields) async throws -> SettingsTransferGroupResult {
        let current = try await settings()
        var invalid = 0
        var applied = 0
        for key in ["apiBase", "imageBase", "apiKey", "accessToken", "language", "region", "includeAdult"] {
            guard let raw = fields[key] else { continue }
            let value: RuntimeValue?
            if key == "includeAdult" { value = JSONObject.bool(raw).map(RuntimeValue.bool) }
            else { value = JSONObject.str(raw).map(RuntimeValue.string) }
            guard let value else { invalid += 1; continue }
            do { _ = try await updateSettings([key: value]); applied += 1 }
            catch { invalid += 1 }
        }
        let after = try await settings()
        let changed = after != current
        return SettingsTransferGroupResult(domain: "film", group: "tmdb", applied: changed ? applied : 0,
            unchanged: changed ? 0 : (invalid == 0 ? 1 : 0), unadopted: invalid, touched: changed)
    }
}

/// The native repository is the only editable settings owner.
public struct FilmDoubanSettingsService: Sendable {
    private let settingsRepository: FilmSettingsRepository
    public init(settingsRepository: FilmSettingsRepository) {
        self.settingsRepository = settingsRepository
    }

    public func settings() async throws -> FilmDoubanSettings {
        try Task.checkCancellation()
        let record = try await settingsRepository.readDouban().value ?? .defaults
        try Task.checkCancellation()
        return record
    }

    public func updateSettings(_ patch: RuntimeObject) async throws -> FilmDoubanSettings {
        try Task.checkCancellation()
        let saved = try await settingsRepository.updateDouban { current in
            var record = current ?? .defaults
            if let v = patch["apiBase"] {
                let text = try FilmMetadataSettingsNormalizer.text(v)
                record.apiBase = try FilmMetadataSettingsNormalizer.endpoint(
                    text.isEmpty ? FilmDoubanSettings.defaults.apiBase : text, proxy: false)
            }
            if let v = patch["searchBase"] {
                let text = try FilmMetadataSettingsNormalizer.text(v)
                record.searchBase = try FilmMetadataSettingsNormalizer.endpoint(
                    text.isEmpty ? FilmDoubanSettings.defaults.searchBase : text, proxy: false)
            }
            if let v = patch["imageBase"] {
                let text = try FilmMetadataSettingsNormalizer.text(v)
                record.imageBase = try FilmMetadataSettingsNormalizer.endpoint(
                    text.isEmpty ? FilmDoubanSettings.defaults.imageBase : text, proxy: false)
            }
            if let v = patch["apiProxy"] {
                record.apiProxy = try FilmMetadataSettingsNormalizer.endpoint(try FilmMetadataSettingsNormalizer.text(v), proxy: true)
            }
            if let v = patch["imageProxy"] {
                record.imageProxy = try FilmMetadataSettingsNormalizer.endpoint(try FilmMetadataSettingsNormalizer.text(v), proxy: true)
            }
            if let v = patch["cookie"] {
                record.cookie = FilmMetadataSettingsNormalizer.trim(try FilmMetadataSettingsNormalizer.text(v))
            }
            return record
        }
        return saved.value
    }
}

extension FilmDoubanSettingsService {
    public func exportTransferFields() async throws -> [String: Any] {
        let value = try await settings()
        return ["apiBase": value.apiBase, "searchBase": value.searchBase, "imageBase": value.imageBase, "apiProxy": value.apiProxy, "imageProxy": value.imageProxy, "cookie": value.cookie]
    }
    public func importTransferFields(_ fields: JSONObject.Fields) async throws -> SettingsTransferGroupResult {
        let current = try await settings()
        var invalid = 0
        var applied = 0
        for key in ["apiBase", "searchBase", "imageBase", "apiProxy", "imageProxy", "cookie"] {
            guard let raw = fields[key] else { continue }
            guard let text = JSONObject.str(raw) else { invalid += 1; continue }
            do { _ = try await updateSettings([key: .string(text)]); applied += 1 }
            catch { invalid += 1 }
        }
        let after = try await settings()
        let changed = after != current
        return SettingsTransferGroupResult(domain: "film", group: "douban", applied: changed ? applied : 0,
            unchanged: changed ? 0 : (invalid == 0 ? 1 : 0), unadopted: invalid, touched: changed)
    }
}

public struct FilmTMDBSettings: Equatable, Sendable {
    public var apiBase: String, imageBase: String, apiKey: String, accessToken: String
    public var language: String, region: String, includeAdult: Bool
    public init(apiBase: String, imageBase: String, apiKey: String, accessToken: String,
                language: String, region: String, includeAdult: Bool) {
        self.apiBase = apiBase; self.imageBase = imageBase; self.apiKey = apiKey
        self.accessToken = accessToken; self.language = language; self.region = region; self.includeAdult = includeAdult
    }
    public static let defaults = FilmTMDBSettings(
        apiBase: "https://api.themoviedb.org/3", imageBase: "https://image.tmdb.org",
        apiKey: "", accessToken: "", language: "zh-CN", region: "CN", includeAdult: false
    )
    public var apiToken: String { accessToken.isEmpty ? apiKey : accessToken }
}

public struct FilmDoubanSettings: Equatable, Sendable {
    public var apiBase: String, searchBase: String, imageBase: String
    public var apiProxy: String, imageProxy: String, cookie: String
    public init(apiBase: String, searchBase: String, imageBase: String,
                apiProxy: String, imageProxy: String, cookie: String) {
        self.apiBase = apiBase; self.searchBase = searchBase; self.imageBase = imageBase
        self.apiProxy = apiProxy; self.imageProxy = imageProxy; self.cookie = cookie
    }
    public static let defaults = FilmDoubanSettings(
        apiBase: "https://m.douban.com", searchBase: "https://search.douban.com",
        imageBase: "https://img3.doubanio.com", apiProxy: "", imageProxy: "", cookie: ""
    )
}
