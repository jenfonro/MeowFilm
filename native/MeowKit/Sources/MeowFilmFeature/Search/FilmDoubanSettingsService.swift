import Foundation
import MeowJSON
import MeowRuntime

public struct FilmDoubanSettings: Equatable, Sendable {
    public let apiBase: String
    public let searchBase: String
    public let imageBase: String
    public let apiProxy: String
    public let imageProxy: String
    public let cookie: String

    init(_ record: FilmDoubanSettingsRecord) {
        apiBase = record.apiBase
        searchBase = record.searchBase
        imageBase = record.imageBase
        apiProxy = record.apiProxy
        imageProxy = record.imageProxy
        cookie = record.cookie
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
        return FilmDoubanSettings(record)
    }

    public func updateSettings(_ patch: RuntimeObject) async throws -> FilmDoubanSettings {
        try Task.checkCancellation()
        let saved = try await settingsRepository.updateDouban { current in
            var record = current ?? .defaults
            if let v = patch["apiBase"] {
                let text = try FilmMetadataSettingsNormalizer.text(v)
                record.apiBase = try FilmMetadataSettingsNormalizer.endpoint(
                    text.isEmpty ? FilmDoubanSettingsRecord.defaults.apiBase : text, proxy: false)
            }
            if let v = patch["searchBase"] {
                let text = try FilmMetadataSettingsNormalizer.text(v)
                record.searchBase = try FilmMetadataSettingsNormalizer.endpoint(
                    text.isEmpty ? FilmDoubanSettingsRecord.defaults.searchBase : text, proxy: false)
            }
            if let v = patch["imageBase"] {
                let text = try FilmMetadataSettingsNormalizer.text(v)
                record.imageBase = try FilmMetadataSettingsNormalizer.endpoint(
                    text.isEmpty ? FilmDoubanSettingsRecord.defaults.imageBase : text, proxy: false)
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
        return FilmDoubanSettings(saved.value)
    }
}

extension FilmDoubanSettingsService {
    public func exportTransferFields() async throws -> [String: Any] {
        let value = try await settings()
        return ["apiBase": value.apiBase, "searchBase": value.searchBase, "imageBase": value.imageBase, "apiProxy": value.apiProxy, "imageProxy": value.imageProxy, "cookie": value.cookie]
    }
    @discardableResult public func importTransferFields(_ fields: JSONObject.Fields) async throws -> Bool {
            var patch: RuntimeObject = [:]
            for key in ["apiBase", "searchBase", "imageBase", "apiProxy", "imageProxy", "cookie"] {
                guard let s = JSONObject.str(fields[key]) else { continue }
                patch[key] = .string(s)
            }
            if !patch.isEmpty {
                _ = try await updateSettings(patch)
            }
        return !patch.isEmpty
    }
}
