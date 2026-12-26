import Foundation
import MeowStorage

public struct MusicAccountCachedDetails: Sendable, Equatable {
    public let profile: MusicAccountProfile
    public let profileFetchedAt: Date?
    public let profileExpiresAt: Date?
}

public final class MusicAccountDetailsStore: @unchecked Sendable {
    private let database: SQLiteDatabase
    public init(database: SQLiteDatabase) { self.database = database }

    public func load(platform: MusicAccountPlatform, scope: String, userID: String) throws -> MusicAccountCachedDetails? {
        guard database.isAvailable else { return nil }
        return try database.readSync { db in
            guard let row = try db.queryOne("SELECT account_scope,user_id,profile_fetched_at_ms,profile_expires_at_ms,profile_display_name,profile_avatar,rights_vip,rights_tier,rights_expires_at_ms,rights_checked_at_ms,rights_recheck_at_ms,rights_verification_deferred,rights_error_code,rights_retry_at_ms FROM ios_music_account_details WHERE platform=?", [.text(platform.rawValue)], map: { row in
                (try row.text(0), try row.text(1), try row.optionalDateFromMillis(2), try row.optionalDateFromMillis(3), try row.optionalText(4) ?? "", try row.optionalText(5), try row.optionalBool(6), try row.optionalText(7) ?? "", try row.optionalDateFromMillis(8), try row.optionalDateFromMillis(9), try row.optionalDateFromMillis(10), try row.optionalBool(11) ?? false, try row.optionalText(12), try row.optionalDateFromMillis(13))
            }), row.0 == scope, row.1 == userID else { return nil }
            let levels = try db.query("SELECT level FROM ios_music_account_audio_levels WHERE platform=? ORDER BY position", [.text(platform.rawValue)], map: { try $0.text(0) })
            let membership = MusicAccountMembership(vip: row.6, tier: row.7, expiresAt: row.8, checkedAt: row.9, recheckAt: row.10, retryAt: row.13, verificationDeferred: row.11, errorCode: row.12, audioLevels: levels)
            return .init(profile: .init(nickname: row.4, avatarURL: row.5.flatMap(URL.init(string:)), membership: membership), profileFetchedAt: row.2, profileExpiresAt: row.3)
        }
    }

    public func save(platform: MusicAccountPlatform, scope: String, userID: String, profile: MusicAccountProfile, membership: MusicAccountMembership) throws {
        guard database.isAvailable else { return }
        try database.transactionSync { db in
            try Self.write(db, platform: platform, scope: scope, userID: userID, profile: profile, fetchedAt: Date(), expiresAt: Date().addingTimeInterval(7 * 86400), membership: membership)
        }
    }
    public func saveFailureCooldown(platform: MusicAccountPlatform, scope: String, userID: String, errorCode: Optional<String>, retryAt: Date) throws {
        guard database.isAvailable else { return }
        try database.transactionSync { db in
            let existing = try db.queryOne("SELECT account_scope,user_id FROM ios_music_account_details WHERE platform=?", [.text(platform.rawValue)]) {
                (try $0.text(0), try $0.text(1))
            }
            if let existing, existing.0 == scope, existing.1 == userID {
                try db.execute("UPDATE ios_music_account_details SET rights_error_code=?,rights_retry_at_ms=? WHERE platform=?",
                    [.optional(errorCode), .epochMillis(retryAt), .text(platform.rawValue)])
            } else {
                try db.execute("DELETE FROM ios_music_account_details WHERE platform=?", [.text(platform.rawValue)])
                try db.execute("INSERT INTO ios_music_account_details(platform,account_scope,user_id,rights_error_code,rights_retry_at_ms) VALUES(?,?,?,?,?)",
                    [.text(platform.rawValue), .text(scope), .text(userID), .optional(errorCode), .epochMillis(retryAt)])
            }
        }
    }
    public func clear(platform: MusicAccountPlatform) throws {
        guard database.isAvailable else { return }
        try database.transactionSync { try $0.execute("DELETE FROM ios_music_account_details WHERE platform=?", [.text(platform.rawValue)]) }
    }
    public func clearAll() throws {
        guard database.isAvailable else { return }
        try database.transactionSync { try $0.execute("DELETE FROM ios_music_account_details") }
    }

    private static func write(_ db: SQLiteConnection, platform: MusicAccountPlatform, scope: String, userID: String, profile: MusicAccountProfile, fetchedAt: Date, expiresAt: Date, membership: MusicAccountMembership) throws {
        try db.execute("INSERT INTO ios_music_account_details(platform,account_scope,user_id,profile_fetched_at_ms,profile_expires_at_ms,profile_platform,profile_user_id,profile_display_name,profile_avatar,rights_vip,rights_tier,rights_expires_at_ms,rights_checked_at_ms,rights_recheck_at_ms,rights_verification_deferred,rights_error_code,rights_retry_at_ms) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(platform) DO UPDATE SET account_scope=excluded.account_scope,user_id=excluded.user_id,profile_fetched_at_ms=excluded.profile_fetched_at_ms,profile_expires_at_ms=excluded.profile_expires_at_ms,profile_platform=excluded.profile_platform,profile_user_id=excluded.profile_user_id,profile_display_name=excluded.profile_display_name,profile_avatar=excluded.profile_avatar,rights_vip=excluded.rights_vip,rights_tier=excluded.rights_tier,rights_expires_at_ms=excluded.rights_expires_at_ms,rights_checked_at_ms=excluded.rights_checked_at_ms,rights_recheck_at_ms=excluded.rights_recheck_at_ms,rights_verification_deferred=excluded.rights_verification_deferred,rights_error_code=excluded.rights_error_code,rights_retry_at_ms=excluded.rights_retry_at_ms", [.text(platform.rawValue),.text(scope),.text(userID),.optionalEpochMillis(fetchedAt),.optionalEpochMillis(expiresAt),.text(platform.rawValue),.text(userID),.text(profile.nickname),.optional(profile.avatarURL?.absoluteString),.optional(membership.vip),.text(membership.tier),.optionalEpochMillis(membership.expiresAt),.optionalEpochMillis(membership.checkedAt),.optionalEpochMillis(membership.recheckAt),.bool(membership.verificationDeferred),.optional(membership.errorCode),.optionalEpochMillis(membership.retryAt)])
        try db.execute("DELETE FROM ios_music_account_audio_levels WHERE platform=?", [.text(platform.rawValue)])
        for (position, level) in membership.audioLevels.enumerated() { try db.execute("INSERT INTO ios_music_account_audio_levels(platform,position,level) VALUES(?,?,?)", [.text(platform.rawValue),.integer(position),.text(level)]) }
    }
}
