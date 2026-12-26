import Foundation
import MeowStorage
import MeowRuntime
import MeowMusicPlatform

final class MusicNeteaseFeedbackOutbox {
    private let database: SQLiteDatabase
    private var scope: String?
    private var authorization = MusicQueueAuthorization()
    private var admissions: [UUID: Bool] = [:]
    private static let columns = ["event_id", "instance", "scope", "phase", "native_id", "source", "source_id",
        "algorithm", "heartbeat", "listened", "media", "rate", "occurred_at_ms", "reason", "state", "start_confirmed"]
    init(database: SQLiteDatabase) { self.database = database }
    func prepare(enabled: Bool) throws {
        authorization.revoke()
        authorization = .init()
        admissions.removeAll()
        try database.transactionSync { db in
            if !enabled { try db.execute("DELETE FROM ios_music_feedback_outbox") }
            else {
                try db.execute("DELETE FROM ios_music_feedback_outbox WHERE instance IN (SELECT instance FROM ios_music_feedback_outbox WHERE state='inflight' AND phase='start')")
                try db.execute("DELETE FROM ios_music_feedback_outbox WHERE state='inflight' OR occurred_at_ms<?",
                    [.epochMillis(Date().addingTimeInterval(-7 * 86_400))])
            }
        }
    }
    func activate(scope: String) throws {
        if self.scope == scope { return }
        authorization.revoke()
        authorization = .init()
        admissions.removeAll()
        self.scope = scope
        try database.transactionSync { try $0.execute("DELETE FROM ios_music_feedback_outbox WHERE scope<>?", [.text(scope)]) }
    }
    func enqueue(_ report: MusicPlaybackFeedbackReport, scope: String) throws -> MusicPlaybackFeedbackReceipt {
        try authorization.check()
        guard self.scope == scope else { throw MusicServiceError.staleAccess }
        if report.event == .end, admissions[report.instanceID] == nil { return .unconfirmed }
        let entry = Entry(report, scope: scope, startConfirmed: admissions[report.instanceID] == true)
        _ = try entry.eventBody()
        try database.transactionSync { db in
            let placeholders = Array(repeating: "?", count: Self.columns.count).joined(separator: ",")
            try db.execute("INSERT OR IGNORE INTO ios_music_feedback_outbox(" + Self.columns.joined(separator: ",") + ") VALUES(" + placeholders + ")", entry.sqliteValues)
        }
        if report.event == .start { admissions[report.instanceID] = false }
        else { admissions.removeValue(forKey: report.instanceID) }
        return .registered
    }
    func next() throws -> (Entry, MusicQueueAuthorization)? {
        try authorization.check()
        guard let scope else { return nil }
        let value = try database.transactionSync { db -> Entry? in
            guard let entry = try db.queryOne("SELECT " + Self.columns.joined(separator: ",") + " FROM ios_music_feedback_outbox WHERE scope=? AND state='pending' AND (phase='start' OR start_confirmed=1) ORDER BY occurred_at_ms,event_id LIMIT 1", [.text(scope)], map: { try Entry(cursor: $0) }) else { return nil }
            try db.execute("UPDATE ios_music_feedback_outbox SET state='inflight' WHERE event_id=? AND state='pending'", [.text(entry.id.uuidString)])
            return entry
        }
        return value.map { ($0, authorization) }
    }
    func complete(_ entry: Entry, confirmed: Bool, notSent: Bool) throws {
        try database.transactionSync { db in
            if notSent {
                try db.execute("UPDATE ios_music_feedback_outbox SET state='pending' WHERE event_id=?", [.text(entry.id.uuidString)])
            } else {
                try db.execute("DELETE FROM ios_music_feedback_outbox WHERE event_id=?", [.text(entry.id.uuidString)])
                if entry.phase == .start {
                    if confirmed {
                        try db.execute("UPDATE ios_music_feedback_outbox SET start_confirmed=1 WHERE instance=?", [.text(entry.instance.uuidString)])
                    } else { try db.execute("DELETE FROM ios_music_feedback_outbox WHERE instance=?", [.text(entry.instance.uuidString)]) }
                }
            }
        }
        if entry.phase == .start, !notSent {
            if confirmed, admissions[entry.instance] != nil { admissions[entry.instance] = true }
            else if !confirmed { admissions.removeValue(forKey: entry.instance) }
        }
    }
    func suspend(preserving: Bool) throws {
        authorization.revoke()
        scope = nil
        admissions.removeAll()
        guard database.isAvailable else { return }
        try database.transactionSync { db in
            if preserving {
                try db.execute("DELETE FROM ios_music_feedback_outbox WHERE instance IN (SELECT instance FROM ios_music_feedback_outbox WHERE state='inflight' AND phase='start') OR state='inflight'")
            } else { try db.execute("DELETE FROM ios_music_feedback_outbox") }
        }
    }
    struct Entry: Codable, Equatable, Sendable {
        enum Phase: String, Codable { case start, end }
        enum State: String, Codable { case pending, inflight }
        let id: UUID, instance: UUID
        let scope: String
        let phase: Phase
        let nativeID: String, source: String, sourceID: String, algorithm: String
        let heartbeat: Bool
        let listened: Double, media: Double, rate: Double
        let occurredAt: TimeInterval
        let reason: String?
        var state: State = .pending
        var startConfirmed = false

        init(_ report: MusicPlaybackFeedbackReport, scope: String, startConfirmed: Bool) {
            id = UUID(); instance = report.instanceID; self.scope = scope
            phase = report.event == .start ? .start : .end
            nativeID = report.target.nativeID; source = report.target.source; sourceID = report.target.sourceID
            algorithm = report.target.algorithm; listened = report.listened
            heartbeat = report.target.origin?.kind == .heartbeat
            media = report.mediaListened; rate = report.rate
            occurredAt = report.occurredAt; reason = report.reason?.rawValue
            self.startConfirmed = startConfirmed
        }
        init(cursor: SQLiteCursor) throws {
            guard let phase = Phase(rawValue: try cursor.text(3)),
                  let state = State(rawValue: try cursor.text(14)) else {
                throw SQLiteStorageError.invalidValue
            }
            self.id = try cursor.uuid(0)
            self.instance = try cursor.uuid(1)
            self.scope = try cursor.text(2)
            self.phase = phase
            self.nativeID = try cursor.text(4)
            self.source = try cursor.text(5)
            self.sourceID = try cursor.text(6)
            self.algorithm = try cursor.text(7)
            self.heartbeat = try cursor.bool(8)
            self.listened = try cursor.double(9)
            self.media = try cursor.double(10)
            self.rate = try cursor.double(11)
            self.occurredAt = Double(try cursor.int64(12)) / 1000.0
            self.reason = try cursor.optionalText(13)
            self.state = state
            self.startConfirmed = try cursor.bool(15)
        }
        var sqliteValues: [SQLiteValue] {
            let occurredAtMs = Int64((occurredAt * 1000.0).rounded())
            return [
                .text(id.uuidString),
                .text(instance.uuidString),
                .text(scope),
                .text(phase.rawValue),
                .text(nativeID),
                .text(source),
                .text(sourceID),
                .text(algorithm),
                .bool(heartbeat),
                .real(listened),
                .real(media),
                .real(rate),
                .integer(max(0, occurredAtMs)),
                .optional(reason),
                .text(state.rawValue),
                .bool(startConfirmed)
            ]
        }
        func eventBody() throws -> Data {
            guard [listened, media, rate, occurredAt].allSatisfy({ $0.isFinite && $0 >= 0 }), rate > 0,
                  phase == .start ? listened == 0 && media == 0 && reason == nil :
                    reason.flatMap(MusicPlaybackFeedbackReport.Reason.init(rawValue:)) != nil else {
                throw MusicServiceError.invalidRequest
            }
            return try RuntimeJSON.encode(.object([
                "event": .string(phase.rawValue), "occurredAt": .number(occurredAt),
                "listened": .number(listened), "mediaListened": .number(media), "rate": .number(rate),
                "reason": reason.map(RuntimeValue.string) ?? .null,
                "target": .object(["nativeId": .string(nativeID), "source": .string(source), "sourceId": .string(sourceID),
                                    "algorithm": .string(algorithm), "origin": .object(["kind": .string(heartbeat ? "heartbeat" : "")])])
            ]))
        }
    }
}
