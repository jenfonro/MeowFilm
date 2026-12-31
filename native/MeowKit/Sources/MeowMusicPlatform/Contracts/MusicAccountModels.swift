import Foundation


public enum MusicAccountCredentialError: Error, Equatable, Sendable {
    case emptySiteKey, emptyUserID, emptyCookie
}

public struct AccountCredential: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public let siteKey: String
    public let userID: String
    public let cookie: String
    public init(siteKey: String, userID: String, cookie: String) throws {
        guard !siteKey.isEmpty else { throw MusicAccountCredentialError.emptySiteKey }
        guard !userID.isEmpty else { throw MusicAccountCredentialError.emptyUserID }
        guard !cookie.isEmpty else { throw MusicAccountCredentialError.emptyCookie }
        self.siteKey = siteKey; self.userID = userID; self.cookie = cookie
    }
    public var description: String { "AccountCredential(<redacted>)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: ["value": "<redacted>"]) }
}
public struct MusicAccountStatus: Sendable, Equatable, Identifiable {
    public enum Phase: String, Sendable {
        case signedOut, signingIn, requiresValidation, signedIn, unavailable, removalPending
        public var title: String {
            switch self {
            case .signedOut: "未登录"; case .signingIn: "登录中"; case .requiresValidation: "待验证"
            case .signedIn: "已登录"; case .unavailable: "不可用"; case .removalPending: "退出未完成"
            }
        }
    }
    public let platform: MusicAccountPlatform, phase: Phase, canLogin: Bool
    public let profile: MusicAccountProfile?, playbackFeedbackAvailable: Bool
    public let shareEnabled: Bool
    public var nickname: String { profile?.nickname ?? "" }
    public var id: MusicAccountPlatform { platform }
    public init(platform: MusicAccountPlatform, phase: Phase, canLogin: Bool = false,
                profile: MusicAccountProfile? = nil, playbackFeedbackAvailable: Bool = false,
                shareEnabled: Bool = false) {
        self.platform = platform; self.phase = phase; self.canLogin = canLogin
        self.profile = profile; self.playbackFeedbackAvailable = playbackFeedbackAvailable
        self.shareEnabled = shareEnabled
    }
}

public struct MusicAccountMembership: Codable, Sendable, Equatable {
    public let vip: Bool?, tier: String, expiresAt: Date?
    public let checkedAt: Date?, recheckAt: Date?
    public let verificationDeferred: Bool
    public let errorCode: String?
    public let audioLevels: [String]
    public init(vip: Bool? = nil, tier: String = "", expiresAt: Date? = nil, checkedAt: Date? = nil,
                recheckAt: Date? = nil, verificationDeferred: Bool = false,
                errorCode: String? = nil, audioLevels: [String] = []) {
        self.vip = vip; self.tier = tier; self.expiresAt = expiresAt
        self.checkedAt = checkedAt; self.recheckAt = recheckAt
        self.verificationDeferred = verificationDeferred; self.errorCode = errorCode; self.audioLevels = audioLevels
    }
    public init(from decoder: Decoder) throws {
        enum K: String, CodingKey { case vip, tier, expiresAt, checkedAt, recheckAt, verificationDeferred, errorCode, audioLevels }
        let c = try decoder.container(keyedBy: K.self)
        vip = try c.decodeIfPresent(Bool.self, forKey: .vip)
        tier = try c.decodeIfPresent(String.self, forKey: .tier) ?? ""
        expiresAt = try c.decodeIfPresent(Date.self, forKey: .expiresAt)
        checkedAt = try c.decodeIfPresent(Date.self, forKey: .checkedAt)
        recheckAt = try c.decodeIfPresent(Date.self, forKey: .recheckAt)
        verificationDeferred = try c.decodeIfPresent(Bool.self, forKey: .verificationDeferred) ?? false
        errorCode = try c.decodeIfPresent(String.self, forKey: .errorCode)
        audioLevels = try c.decodeIfPresent([String].self, forKey: .audioLevels) ?? []
    }
}

public struct MusicAccountProfile: Codable, Sendable, Equatable {
    public let nickname: String, avatarURL: URL?, membership: MusicAccountMembership
    public init(nickname: String = "", avatarURL: URL? = nil, membership: MusicAccountMembership = .init()) {
        self.nickname = nickname; self.avatarURL = avatarURL; self.membership = membership
    }
    public init(from decoder: Decoder) throws {
        enum K: String, CodingKey { case nickname, avatarURL, membership }
        let c = try decoder.container(keyedBy: K.self)
        nickname = try c.decodeIfPresent(String.self, forKey: .nickname) ?? ""
        avatarURL = try c.decodeIfPresent(URL.self, forKey: .avatarURL)
        membership = try c.decodeIfPresent(MusicAccountMembership.self, forKey: .membership) ?? .init()
    }
}

public enum MusicAccountLoginMethod: String, Sendable, CaseIterable {
    case sms, qr
    public var title: String { self == .sms ? "验证码登录" : "二维码登录" }
}

public struct MusicSMSSendReceipt: Sendable, Equatable {
    public let retryAt: Date
    public init(retryAt: Date) { self.retryAt = retryAt }
}

public struct MusicSMSFailure: Error, LocalizedError, Sendable {
    public enum Detail: Sendable, Equatable { case invalidPhone, invalidCode, accountSelectionRequired }
    public let reason: MusicServiceError
    public let retryAt: Date?
    public let detail: Detail?
    public init(reason: MusicServiceError, retryAt: Date? = nil, detail: Detail? = nil) {
        self.reason = reason; self.retryAt = retryAt; self.detail = detail
    }
    public var errorDescription: String? {
        switch detail {
        case .invalidPhone: return "验证码发送失败，手机号无效"
        case .invalidCode: return "验证码错误或已过期"
        case .accountSelectionRequired: return "该手机号关联多个账号，请使用二维码登录"
        case nil: return reason.localizedDescription
        }
    }
}

public struct MusicLoginChallenge: Sendable, Identifiable {
    public let id: UUID
    public let platform: MusicAccountPlatform
    public let image: Data
    public let expiresAt: Date
    public init(id: UUID, platform: MusicAccountPlatform, image: Data, expiresAt: Date) {
        self.id = id; self.platform = platform; self.image = image; self.expiresAt = expiresAt
    }
}

public enum MusicLoginProgress: String, Sendable {
    case waiting, scanned, confirmed, expired
    public var title: String {
        switch self { case .waiting: return "等待扫码"; case .scanned: return "已扫码"; case .confirmed: return "已登录"; case .expired: return "二维码已过期" }
    }
}

public enum MusicAccountTransferError: Error, LocalizedError, Sendable, Equatable {
    case invalidFile, noAccounts, fileOperation
    public var errorDescription: String? {
        switch self {
        case .invalidFile: return "账号文件格式无效"
        case .noAccounts: return "无可导出账号"
        case .fileOperation: return "账号文件无法读取或保存"
        }
    }
}

public enum MusicAccountConflictResolution: Sendable, Equatable { case skip, overwrite, cancel }

public struct MusicAccountImportPlan: Equatable, Sendable, CustomStringConvertible, CustomReflectable {
    public let conflicts: [MusicAccountPlatform]
    let entries: [MusicAccountTransferEntry]
    let baselines: [MusicAccountPlatform: MusicAccountSnapshot]
    public var description: String { "MusicAccountImportPlan(<redacted>)" }
    public var customMirror: Mirror { Mirror(self, children: ["value": "<redacted>"]) }
}

public enum MusicAccountDrainReason: Sendable, Equatable {
    case credentialRefresh(userID: String, scope: String)
    case signedIn(userID: String, scope: String)
    case signedOut
    case closing
}

public struct MusicAccountImportReceipt: Sendable, Equatable {
    public let imported: [MusicAccountPlatform]
    public let skipped: [MusicAccountPlatform]
    public let cancelled: Bool
    public let failed: [MusicAccountPlatform]
    public let publishWarnings: [MusicAccountPlatform]
    public init(imported: [MusicAccountPlatform], skipped: [MusicAccountPlatform], cancelled: Bool, failed: [MusicAccountPlatform] = [], publishWarnings: [MusicAccountPlatform] = []) {
        self.imported = imported; self.skipped = skipped; self.cancelled = cancelled; self.failed = failed; self.publishWarnings = publishWarnings
    }
}

public struct MusicAccountImportSummary: Sendable, Equatable {
    public var imported: [MusicAccountPlatform] = []
    public var skipped: [MusicAccountPlatform] = []
    public var failed: [MusicAccountPlatform] = []
    public var cancelled: [MusicAccountPlatform] = []
    public init() {}
    public var message: String {
        [("已导入", imported), ("已跳过", skipped), ("失败", failed), ("已取消", cancelled)]
            .map { title, platforms in
                title + " \(platforms.count)" + (platforms.isEmpty ? "" : "：" + platforms.map(\.title).joined(separator: "、"))
            }.joined(separator: "\n")
    }
}

public struct MusicAccountSnapshot: Equatable, Sendable {
    public let platform: MusicAccountPlatform
    public let generation: Int
    public let scope: String?
    public let validatedAt: Date?
    public let userID: String?
    public let profile: MusicAccountProfile?
    public let shareEnabled: Bool
    let credential: AccountCredential?
    public var isSignedIn: Bool { credential != nil }
    public init(platform: MusicAccountPlatform, generation: Int, scope: String?, validatedAt: Date?,
                userID: String?, profile: MusicAccountProfile?, credential: AccountCredential?,
                shareEnabled: Bool = false) {
        self.platform = platform
        self.generation = generation
        self.scope = scope
        self.validatedAt = validatedAt
        self.userID = userID
        self.profile = profile
        self.credential = credential
        self.shareEnabled = shareEnabled
    }
    public var status: MusicAccountStatus {
        .init(platform: platform, phase: credential == nil ? .signedOut : validatedAt == nil ? .requiresValidation : .signedIn,
              canLogin: true, profile: profile,
              playbackFeedbackAvailable: validatedAt != nil,
              shareEnabled: shareEnabled)
    }
}

public struct MusicAccountChange: Equatable, Sendable {
    public let previous: MusicAccountSnapshot
    public let current: MusicAccountSnapshot
}

