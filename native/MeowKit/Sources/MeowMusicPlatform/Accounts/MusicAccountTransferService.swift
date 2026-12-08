import Foundation
import MeowJSON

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
        for platform in MusicAccountPlatform.allCases {
            let baseline = try await sessions.snapshot(platform: platform)
            let credential = try entries.first { $0.platform == platform }.map(MusicAccountTransfer.credential)
            _ = try await sessions.replace(platform: platform, credential: credential,
                profile: credential.map { _ in .init(nickname: "") }, validatedAt: nil, expected: baseline)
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
        var imported: [MusicAccountPlatform] = [], skipped: [MusicAccountPlatform] = []
        for entry in plan.entries {
            if resolution == .skip, plan.conflicts.contains(entry.platform) { skipped.append(entry.platform); continue }
            let baseline = plan.baselines[entry.platform]!
            try await sessions.check(baseline)
            let verified = try await sessions.verify(MusicAccountTransfer.credential(entry), platform: entry.platform)
            _ = try await sessions.replace(platform: entry.platform, credential: verified.credential,
                profile: verified.profile, validatedAt: Date(), expected: baseline)
            imported.append(entry.platform)
        }
        return .init(imported: imported, skipped: skipped, cancelled: false)
    }
}

extension MusicAccountTransferService {
    public func exportTransferJSON() async throws -> Any {
        try JSONObject.decodeValue(MusicAccountTransfer.encode(try await exportTransferEntries()))
    }
    public func importOfflineTransferJSON(_ value: Any) async throws {
        try await importOfflineTransferEntries(MusicAccountTransfer.decode(JSONObject.encode(value)))
    }
}
