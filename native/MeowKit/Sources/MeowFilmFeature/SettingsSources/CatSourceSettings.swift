import Foundation
import MeowRuntime
import CryptoKit

/// Editable intent only. Source bytes and installation facts belong to CatRuntime.
public struct CatSourceConfiguration: Equatable, Sendable {
    let installationId: String
    var name: String
    var sourceType: String
    var sourceUrl: String?
    var localPath: String?
    var localHash: String?
    var enabled: Bool
    var inputRevision: Int64

    init(installationId: String, name: String, sourceType: String, sourceUrl: String?,
         localPath: String?, localHash: String?, enabled: Bool, inputRevision: Int64) {
        self.installationId = installationId
        self.name = name
        self.sourceType = sourceType
        self.sourceUrl = sourceUrl
        self.localPath = localPath
        self.localHash = localHash
        self.enabled = enabled
        self.inputRevision = inputRevision
    }

    func matches(_ cat: FilmCatSource) -> Bool {
        installationId == cat.installationId && inputRevision == cat.inputRevision &&
            enabled == cat.enabled && sourceType == cat.sourceType && sourceUrl == cat.sourceUrl
    }

    func hasSameInput(as other: Self) -> Bool {
        sourceType == other.sourceType && sourceUrl == other.sourceUrl &&
            localPath == other.localPath && localHash == other.localHash
    }
}

struct CatSourceSettings: Sendable {
    let repository: FilmSettingsRepository

    func read() async throws -> [CatSourceConfiguration] {
        let value = try await repository.readCatSources().value ?? .empty
        return value.scripts
    }

    func readPanInterception() async throws -> [PanProviderID: Bool] {
        let value = try await repository.readCatSources().value ?? .empty
        return Self.panInterception(value)
    }

    func savePanInterception(_ provider: PanProviderID, enabled: Bool) async throws -> (value: [PanProviderID: Bool], change: RuntimeSettingsChange?) {
        let saved = try await repository.updateCatSources({ original in
            var value = original ?? .empty
            var providers = Dictionary(uniqueKeysWithValues: value.providers.map { ($0.provider, $0.enabled) })
            providers[provider.rawValue] = enabled
            value.providers = providers.keys.sorted().map { FilmCatProviderRecord(provider: $0, enabled: providers[$0]!) }
            return value
        }, notify: false)
        return (Self.panInterception(saved.value), saved.change)
    }

    private static func panInterception(_ value: CatSourcesSettings) -> [PanProviderID: Bool] {
        let map = Dictionary(uniqueKeysWithValues: value.providers.map { ($0.provider, $0.enabled) })
        return Dictionary(uniqueKeysWithValues: PanProviderID.allCases.map { provider in
            (provider, map[provider.rawValue] != false)
        })
    }

    func change(_ edit: @escaping @Sendable ([CatSourceConfiguration]) throws -> [CatSourceConfiguration]) async throws -> (value: [CatSourceConfiguration], change: RuntimeSettingsChange?) {
        let saved = try await repository.updateCatSources({ original in
            var value = original ?? .empty
            let previous = value.scripts
            let next = try edit(previous)
            value.scripts = next
            return value
        }, notify: false)
        return (saved.value.scripts, saved.change)
    }

    static func validateSource(name: String, type: String, url: String?) throws {
        guard !trim(name).isEmpty, !hasControls(name), ["local", "network"].contains(type) else {
            throw FilmSourceError(code: "INVALID_ARGUMENT")
        }
        if type == "network" {
            guard let url, !hasControls(url), let endpoint = URLComponents(string: url),
                  ["http", "https"].contains(endpoint.scheme?.lowercased() ?? ""),
                  endpoint.host?.isEmpty == false else { throw FilmSourceError(code: "INVALID_ARGUMENT") }
        } else if url != nil { throw FilmSourceError(code: "INVALID_ARGUMENT") }
    }

    static func nextRevision(_ value: Int64) -> Int64 {
        value + 1
    }

    static func trim(_ value: String) -> String {
        FilmInputWhitespace.trim(value)
    }

    private static func hasControls(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }
}

/// Prepares an immutable input in the runtime's existing source store. This
/// neither installs a script nor creates another source/configuration owner.
struct CatLocalSourceInput: Sendable {
    let runtimeRoot: URL

    func prepare(_ source: String) throws -> String {
        try Task.checkCancellation()
        guard !CatSourceSettings.trim(source).isEmpty else { throw FilmSourceError(code: "INVALID_SOURCE") }
        guard runtimeRoot.isFileURL, runtimeRoot.path.hasPrefix("/") else {
            throw FilmSourceError(code: "STORAGE_ERROR")
        }
        let bytes = Data(source.utf8)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let root = runtimeRoot.resolvingSymlinksInPath().appendingPathComponent("sources", isDirectory: true)
        let destination = root.appendingPathComponent(hash + ".js")
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destination.path) {
                return hash
            }
            try Task.checkCancellation()
            try bytes.write(to: destination, options: .atomic)
            return hash
        } catch is CancellationError { throw CancellationError() }
        catch let error as FilmSourceError { throw error }
        catch { throw FilmSourceError(code: "STORAGE_ERROR") }
    }
}
