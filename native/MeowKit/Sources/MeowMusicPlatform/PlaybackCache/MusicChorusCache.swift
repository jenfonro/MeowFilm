import Foundation
import MeowDebug
import MeowStorage

public struct MusicChorusCache: Sendable {
    public struct Key: Equatable, Sendable {
        public let scope: String, platform: String, nativeID: String
        public let duration: Double
        public init(scope: String, platform: String, nativeID: String, duration: Double) {
            self.scope = scope; self.platform = platform; self.nativeID = nativeID; self.duration = duration
        }
        var cells: [SQLiteValue] { [.text(scope), .text(platform), .text(nativeID), .real(duration)] }
    }
    private let database: SQLiteDatabase
    private static let lifetime: TimeInterval = 30 * 86_400
    public init(database: SQLiteDatabase) { self.database = database }
    public func value(_ key: Key, actualDuration: Double, at now: Date = Date()) async throws -> MusicChorusPoint? {
        guard database.isAvailable else { return nil }
        let point = try await database.read { db in
            try db.queryOne("SELECT start_sec,end_sec FROM cached_music_chorus WHERE scope=? AND platform=? AND native_id=? AND recording_duration=? AND expires_at_ms>?",
                key.cells + [.epochMillis(now)]) { .init(start: try $0.double(0), end: try $0.double(1)) as MusicChorusPoint }
        }
        return point.flatMap { $0.fits(recordingDuration: key.duration, actualDuration: actualDuration) ? $0 : nil }
    }
    public func put(_ point: MusicChorusPoint, key: Key, at now: Date = Date()) async throws {
        guard database.isAvailable else { return }
        try await database.transaction { db in
            try db.upsert("cached_music_chorus", columns: ["scope","platform","native_id","recording_duration","start_sec","end_sec","updated_at_ms","expires_at_ms"],
                values: key.cells + [.real(point.start), .real(point.end), .epochMillis(now), .epochMillis(now.addingTimeInterval(Self.lifetime))],
                key: ["scope","platform","native_id","recording_duration"])
            try db.execute("DELETE FROM cached_music_chorus WHERE expires_at_ms<=?", [.epochMillis(now)])
            try db.execute("DELETE FROM cached_music_chorus WHERE rowid IN (SELECT rowid FROM cached_music_chorus ORDER BY updated_at_ms DESC LIMIT -1 OFFSET 100)")
        }
    }
    public func clear(platform: MusicAccountPlatform) async throws {
        guard database.isAvailable else { return }
        try await database.transaction { try $0.execute("DELETE FROM cached_music_chorus WHERE platform=?", [.text(platform.rawValue)]) }
    }
    public func clearAll() async throws {
        guard database.isAvailable else { return }
        try await database.transaction { try $0.execute("DELETE FROM cached_music_chorus") }
    }
    public func debugStats() async throws -> DebugJSONValue {
        guard database.isAvailable else { return .object(["available": .bool(false), "entryCount": .int(0), "maximumEntries": .int(100)]) }
        let count = try await database.read { try $0.queryOne("SELECT count(*) FROM cached_music_chorus") { try $0.integer(0) }! }
        return .object(["entryCount": .int(count), "maximumEntries": .int(100)])
    }
}
