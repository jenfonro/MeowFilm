import Foundation
import MeowDebug
import MeowStorage

public struct MusicCachedAudio: Equatable, Sendable {
    public let url: URL
    public let full: Bool?
    public let actualQuality: String?
    public let bitrate: Double?
    public let sampleRate: Double?
    public let duration: Double?
    public let expiresAtMs: Double?

    public init(url: URL, full: Bool? = nil, actualQuality: String? = nil, bitrate: Double? = nil, sampleRate: Double? = nil, duration: Double? = nil, expiresAtMs: Double? = nil) {
        self.url = url
        self.full = full
        self.actualQuality = actualQuality
        self.bitrate = bitrate
        self.sampleRate = sampleRate
        self.duration = duration
        self.expiresAtMs = expiresAtMs
    }

    public var expiresAt: Date? {
        expiresAtMs.map { Date(timeIntervalSince1970: $0 / 1000) }
    }

}

public struct MusicNativeAccountURLCache: Sendable {
    public struct LatestMeasuredRecord: Sendable, Equatable {
        public let requestedQuality: String
        public let delivery: MusicAudioDelivery
        public init(requestedQuality: String, delivery: MusicAudioDelivery) {
            self.requestedQuality = requestedQuality
            self.delivery = delivery
        }
    }
    public static let maximumBytes = 1_024 * 1_024
    public static let retention: TimeInterval = 30 * 86_400
    public struct Key: Hashable, Sendable {
        public let scope: String, platform: String, nativeID: String, quality: String
        public init(scope: String, platform: String, nativeID: String, quality: String) {
            self.scope = scope; self.platform = platform; self.nativeID = nativeID; self.quality = quality
        }
        var cells: [SQLiteValue] { [.text(scope), .text(platform), .text(nativeID), .text(quality)] }
    }
    private let database: SQLiteDatabase
    private var rejected: [Key: [(url: URL, at: Date)]] = [:]
    private static let columns = ["scope","platform","native_id","quality","url","full","actual_quality","bitrate","sample_rate","duration","expires_at_ms","saved_at_ms"]
    private static let bytesSQL = "length(CAST(scope||platform||native_id||quality||url||coalesce(actual_quality,'') AS BLOB))+256"
    public init(database: SQLiteDatabase) { self.database = database }
    public func latestMeasured(scope: String, platform: String, nativeID: String, at now: Date = Date()) throws -> LatestMeasuredRecord? {
        guard database.isAvailable else { return nil }
        return try database.readSync { db in
            try db.queryOne("SELECT quality, actual_quality, bitrate, sample_rate, duration FROM ios_music_audio_urls WHERE scope=? AND platform=? AND native_id=? AND actual_quality IS NOT NULL AND actual_quality<>'' AND saved_at_ms>? ORDER BY saved_at_ms DESC, rowid DESC LIMIT 1",
                [.text(scope), .text(platform), .text(nativeID), .epochMillis(now.addingTimeInterval(-Self.retention))]) { row in
                LatestMeasuredRecord(requestedQuality: try row.text(0), delivery: MusicAudioDelivery(
                    quality: try row.text(1), evidence: .officialResponse, bitrate: try row.optionalDouble(2),
                    sampleRate: try row.optionalDouble(3), duration: try row.optionalDouble(4)))
            }
        }
    }
    public static func validateURL(_ url: URL) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.fragment == nil else { return false }
        let forbidden: Set<String> = ["cookie","authorization","music_u","music_a","musickey","p_skey","skey","p_uin","access_token","refresh_token"]
        return !(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).contains { forbidden.contains($0.name.lowercased()) }
    }
    package mutating func value(for key: Key, at now: Date = Date()) throws -> MusicCachedAudio? {
        guard database.isAvailable else { return nil }
        let value = try database.readSync { db in
            try db.queryOne("SELECT url,full,actual_quality,bitrate,sample_rate,duration,expires_at_ms FROM ios_music_audio_urls WHERE scope=? AND platform=? AND native_id=? AND quality=? AND saved_at_ms>? AND (expires_at_ms IS NULL OR expires_at_ms>?)",
                key.cells + [.epochMillis(now.addingTimeInterval(-Self.retention)), .epochMillis(now.addingTimeInterval(10))]) { c -> MusicCachedAudio in
                guard let url = URL(string: try c.text(0)), Self.validateURL(url) else { throw MusicServiceError.corruptStorage }
                return .init(url: url, full: try c.optionalBool(1), actualQuality: try c.optionalText(2), bitrate: try c.optionalDouble(3),
                    sampleRate: try c.optionalDouble(4), duration: try c.optionalDouble(5), expiresAtMs: try c.optionalInt64(6).map(Double.init))
            }
        }
        guard let value, !isRejected(value.url, for: key, at: now) else { return nil }; return value
    }
    package mutating func put(_ record: MusicCachedAudio, for key: Key, at now: Date = Date()) throws {
        guard database.isAvailable else { return }
        guard Self.validateURL(record.url) else { throw MusicServiceError.invalidMediaCandidate }
        if isRejected(record.url, for: key, at: now) { return }
        try database.transactionSync { db in
            try db.upsert("ios_music_audio_urls", columns: Self.columns, values: key.cells + [.text(record.url.absoluteString),
                record.full.map(SQLiteValue.bool) ?? .null, .optional(record.actualQuality), record.bitrate.map(SQLiteValue.real) ?? .null,
                record.sampleRate.map(SQLiteValue.real) ?? .null, record.duration.map(SQLiteValue.real) ?? .null,
                record.expiresAtMs.map { .integer(Int64($0.rounded())) } ?? .null, .epochMillis(now)], key: Array(Self.columns.prefix(4)))
            try db.execute("DELETE FROM ios_music_audio_urls WHERE saved_at_ms<=? OR (expires_at_ms IS NOT NULL AND expires_at_ms<=?)",
                [.epochMillis(now.addingTimeInterval(-Self.retention)), .epochMillis(now.addingTimeInterval(10))])
            try db.execute("DELETE FROM ios_music_audio_urls WHERE scope NOT IN (SELECT scope FROM ios_music_audio_urls GROUP BY scope ORDER BY max(saved_at_ms) DESC LIMIT 4)")
            try db.execute("DELETE FROM ios_music_audio_urls WHERE rowid IN (SELECT rowid FROM (SELECT rowid,row_number() OVER (PARTITION BY scope ORDER BY saved_at_ms DESC,rowid DESC) AS rank FROM ios_music_audio_urls) WHERE rank>50)")
            while try db.queryOne("SELECT coalesce(sum(" + Self.bytesSQL + "),0) FROM ios_music_audio_urls", map: { try $0.integer(0) })! > Self.maximumBytes {
                try db.execute("DELETE FROM ios_music_audio_urls WHERE rowid=(SELECT rowid FROM ios_music_audio_urls ORDER BY saved_at_ms,rowid LIMIT 1)")
            }
        }
    }
    public func updateMeasured(scope: String, platform: String, nativeID: String, quality: String, delivery: MusicAudioDelivery) throws {
        guard database.isAvailable else { return }
        try database.transactionSync { db in
            try db.execute("UPDATE ios_music_audio_urls SET actual_quality=?,bitrate=?,sample_rate=?,duration=? WHERE scope=? AND platform=? AND native_id=? AND quality=?",
                [.optional(delivery.quality.isEmpty ? nil : delivery.quality),
                 delivery.bitrate.map(SQLiteValue.real) ?? .null,
                 delivery.sampleRate.map(SQLiteValue.real) ?? .null,
                 delivery.duration.map(SQLiteValue.real) ?? .null,
                 .text(scope), .text(platform), .text(nativeID), .text(quality)])
        }
    }
    package mutating func reject(_ url: URL, for key: Key, at now: Date = Date()) throws {
        trimRejections(at: now)
        var values = rejected[key, default: []].filter { $0.url != url }; values.append((url, now)); rejected[key] = Array(values.suffix(8))
        while rejected.count > 200, let oldest = rejected.min(by: { $0.value.last!.at < $1.value.last!.at })?.key { rejected.removeValue(forKey: oldest) }
        guard database.isAvailable else { return }
        try database.transactionSync { try $0.execute("DELETE FROM ios_music_audio_urls WHERE scope=? AND platform=? AND native_id=? AND quality=? AND url=?", key.cells + [.text(url.absoluteString)]) }
    }
    package mutating func isRejected(_ url: URL, for key: Key, at now: Date = Date()) -> Bool {
        trimRejections(at: now); return rejected[key]?.contains { $0.url == url } == true
    }
    private mutating func trimRejections(at now: Date) {
        for key in Array(rejected.keys) {
            let values = rejected[key]!.filter { $0.at <= now.addingTimeInterval(120) && $0.at.addingTimeInterval(120) > now }
            rejected[key] = values.isEmpty ? nil : values
        }
    }
    package mutating func clear(platform: MusicAccountPlatform) throws {
        if database.isAvailable {
            try database.transactionSync { try $0.execute("DELETE FROM ios_music_audio_urls WHERE platform=? AND scope NOT LIKE 'shared:%'", [.text(platform.rawValue)]) }
        }
        rejected = rejected.filter { $0.key.platform != platform.rawValue || $0.key.scope.hasPrefix("shared:") }
    }
    package mutating func clearShared(platform: MusicAccountPlatform? = nil) throws {
        if database.isAvailable {
            try database.transactionSync { db in
                if let platform {
                    try db.execute("DELETE FROM ios_music_audio_urls WHERE platform=? AND scope LIKE 'shared:%'", [.text(platform.rawValue)])
                } else {
                    try db.execute("DELETE FROM ios_music_audio_urls WHERE scope LIKE 'shared:%'")
                }
            }
        }
        rejected = rejected.filter { entry in
            guard entry.key.scope.hasPrefix("shared:") else { return true }
            if let platform { return entry.key.platform != platform.rawValue }
            return false
        }
    }
    package mutating func clearAll() throws {
        if database.isAvailable {
            try database.transactionSync { try $0.execute("DELETE FROM ios_music_audio_urls") }
        }
        rejected.removeAll()
    }
    package func debugStats() throws -> DebugJSONValue {
        guard database.isAvailable else {
            return .object(["available": .bool(false), "entryCount": .int(0), "estimatedBytes": .int(0), "rejectedCount": .int(rejected.count), "capacityBytes": .int(Self.maximumBytes)])
        }
        let stats = try database.readSync { try $0.queryOne("SELECT count(*),coalesce(sum(" + Self.bytesSQL + "),0) FROM ios_music_audio_urls") { (try $0.integer(0), try $0.integer(1)) }! }
        return .object(["entryCount": .int(stats.0), "estimatedBytes": .int(stats.1), "rejectedCount": .int(rejected.count), "capacityBytes": .int(Self.maximumBytes)])
    }
}
