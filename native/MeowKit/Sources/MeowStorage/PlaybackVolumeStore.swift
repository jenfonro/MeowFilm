import Foundation
import MeowContracts

/// Transport volume belongs to a product's playback owner, not an account,
/// media URL or presentation. Playback speed deliberately stays session-only.
@MainActor
public final class PlaybackVolumeStore: PlaybackVolumePersisting {
    private var database: SQLiteDatabase?
    private var values: [String: Double] = [:]
    private var pending: [String: Double] = [:]
    private var writer: Task<Void, Never>?
    private var closed = false
    public private(set) var persistenceError: String?
    public var onPersistenceError: (@MainActor (String) -> Void)?

    public init() {}

    public func bind(database: SQLiteDatabase) async throws {
        guard self.database == nil, !closed else { return }
        let saved = try await database.read { try PlaybackVolumeRepository.loadAll($0) }
        guard !closed else { return }
        self.database = database
        for (owner, volume) in saved where values[owner] == nil {
            values[owner] = volume
        }
        persist()
    }

    public func reload() async throws {
        guard !closed, let database else { throw ContractError.staleSession }
        await writer?.value
        let saved = try await database.read { try PlaybackVolumeRepository.loadAll($0) }
        values = saved
        pending.removeAll()
        persistenceError = nil
    }

    public func volume(for owner: String) -> Double { values[owner] ?? 1 }

    public func exportedVolumes() -> [String: Double] {
        [
            PlaybackVolumeOwner.music.rawValue: volume(for: PlaybackVolumeOwner.music.rawValue),
            PlaybackVolumeOwner.film.rawValue: volume(for: PlaybackVolumeOwner.film.rawValue),
        ]
    }

    public func importVolumes(_ imported: [String: Double]) async throws -> Set<String> {
        guard !closed else { throw ContractError.staleSession }
        for (owner, volume) in imported {
            guard [PlaybackVolumeOwner.music.rawValue, PlaybackVolumeOwner.film.rawValue].contains(owner),
                  volume.isFinite, (0...1).contains(volume) else {
                throw SQLiteStorageError.invalidValue
            }
        }
        await writer?.value
        let batch = imported.filter { values[$0.key] != $0.value }
        guard !batch.isEmpty else { return [] }
        if let database {
            try await database.transaction { try PlaybackVolumeRepository.saveBatch(batch, $0) }
        }
        for (owner, volume) in batch { values[owner] = volume }
        pending = pending.filter { batch[$0.key] == nil }
        persistenceError = nil
        return Set(batch.keys)
    }

    public func saveVolume(_ volume: Double, for owner: String) {
        guard !closed, !owner.isEmpty, owner.utf8.count <= 128, volume.isFinite, (0...1).contains(volume),
              values[owner] != volume, values[owner] != nil || values.count < 128 else { return }
        values[owner] = volume
        pending[owner] = volume
        persist()
    }

    private func persist() {
        guard writer == nil, let database, !pending.isEmpty else { return }
        writer = Task {
            while !pending.isEmpty {
                let batch = pending
                pending.removeAll()
                do {
                    try await database.transaction { db in
                        try PlaybackVolumeRepository.saveBatch(batch, db)
                    }
                    persistenceError = nil
                } catch {
                    persistenceError = "音量保存失败"
                    onPersistenceError?(persistenceError!)
                }
            }
            writer = nil
        }
    }

    public func close() async {
        closed = true
        await writer?.value
        if let database, database.isAvailable {
            _ = try? await database.flush()
        }
    }
}

private enum PlaybackVolumeRepository {
    static func loadAll(_ db: SQLiteConnection) throws -> [String: Double] {
        var result: [String: Double] = [:]
        try db.scan("SELECT owner, volume FROM playback_volume") { cursor in
            let owner = try cursor.text(0)
            let volume = try cursor.double(1)
            guard [PlaybackVolumeOwner.music.rawValue, PlaybackVolumeOwner.film.rawValue].contains(owner), volume.isFinite, (0...1).contains(volume) else {
                throw SQLiteStorageError.corrupt
            }
            result[owner] = volume
        }
        return result
    }

    static func saveBatch(_ batch: [String: Double], _ db: SQLiteConnection) throws {
        for (owner, volume) in batch {
            try db.execute(
                "INSERT INTO playback_volume(owner, revision, volume) VALUES(?, 1, ?) " +
                "ON CONFLICT(owner) DO UPDATE SET volume=excluded.volume, revision=playback_volume.revision+1",
                [.text(owner), .real(volume)]
            )
        }
    }
}
