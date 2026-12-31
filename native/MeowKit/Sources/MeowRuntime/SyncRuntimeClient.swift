import Foundation

public enum SyncProviderKind: String, CaseIterable, Sendable, Equatable {
    case http
    case openlist
    case webdav

    public static let defaultOrder: [SyncProviderKind] = [.http, .openlist, .webdav]

    public var title: String {
        switch self {
        case .http: return "HTTP 服务"
        case .openlist: return "OpenList"
        case .webdav: return "WebDAV"
        }
    }
}

public enum SyncMode: String, CaseIterable, Sendable, Equatable {
    case single
    case server

    public var title: String {
        switch self {
        case .single: return "单人模式"
        case .server: return "服务器模式"
        }
    }
}

public enum SyncServerRole: String, Sendable, Equatable {
    case none
    case admin
    case user

    public var title: String {
        switch self {
        case .none: return "未连接"
        case .admin: return "管理员"
        case .user: return "普通用户"
        }
    }
}

public enum SyncMusicMode: String, CaseIterable, Sendable, Equatable {
    case server
    case shared

    public var title: String {
        switch self {
        case .server: return "服务器模式"
        case .shared: return "共享模式"
        }
    }
}

public struct SyncRemoteDataInfo: Sendable, Equatable {
    public let hasData: Bool
    public let hasRecords: Bool
    public let hasNonEmptyQueue: Bool

    public init(hasData: Bool = false, hasRecords: Bool = false, hasNonEmptyQueue: Bool = false) {
        self.hasData = hasData
        self.hasRecords = hasRecords
        self.hasNonEmptyQueue = hasNonEmptyQueue
    }

    init?(value: RuntimeValue) {
        guard value != .null, case .object = value else { return nil }
        self.hasData = value["hasData"].boolValue ?? false
        self.hasRecords = value["hasRecords"].boolValue ?? false
        self.hasNonEmptyQueue = value["hasNonEmptyQueue"].boolValue ?? false
    }
}

public struct SyncProfileDTO: Sendable, Equatable {
    public let enabled: Bool
    public let providerKind: SyncProviderKind
    public let providerOrder: [SyncProviderKind]
    public let mode: SyncMode
    public let endpoint: String
    public let basePath: String
    public let username: String
    public let hasPassword: Bool
    public let serverUsername: String
    public let hasServerPassword: Bool
    public let serverRole: SyncServerRole
    public let credentialsHidden: Bool
    public let musicSyncMode: SyncMusicMode
    public let novelFollowServer: Bool
    public let deviceId: String
    public let lastServerSeq: Int64
    public let migrationPaused: Bool
    public let migrationStatusText: String
    public let lastSyncedAtMs: Int64
    public let updatedAtMs: Int64
    public let effectiveUsername: String
    public let isServerStandardUser: Bool
    public let isServerAdmin: Bool
    public let pendingInitialConnection: Bool
    public let pendingRemoteInfo: SyncRemoteDataInfo?
    public let clockSkewMs: Int64

    public init(value: RuntimeValue) {
        enabled = value["enabled"].boolValue ?? false
        providerKind = value["providerKind"].stringValue.flatMap(SyncProviderKind.init(rawValue:)) ?? .http
        let parsedOrder = (value["providerOrder"].arrayValue ?? []).compactMap { $0.stringValue.flatMap(SyncProviderKind.init(rawValue:)) }
        providerOrder = parsedOrder.isEmpty ? SyncProviderKind.defaultOrder : parsedOrder
        mode = value["mode"].stringValue.flatMap(SyncMode.init(rawValue:)) ?? .single
        endpoint = value["endpoint"].stringValue ?? ""
        basePath = value["basePath"].stringValue ?? ""
        username = value["username"].stringValue ?? ""
        hasPassword = value["hasPassword"].boolValue ?? false
        serverUsername = value["serverUsername"].stringValue ?? ""
        hasServerPassword = value["hasServerPassword"].boolValue ?? false
        serverRole = value["serverRole"].stringValue.flatMap(SyncServerRole.init(rawValue:)) ?? .none
        credentialsHidden = value["credentialsHidden"].boolValue ?? false
        musicSyncMode = value["musicSyncMode"].stringValue.flatMap(SyncMusicMode.init(rawValue:)) ?? .server
        novelFollowServer = value["novelFollowServer"].boolValue ?? true
        deviceId = value["deviceId"].stringValue ?? ""
        lastServerSeq = value["lastServerSeq"].int64Value ?? 0
        migrationPaused = value["migrationPaused"].boolValue ?? false
        migrationStatusText = value["migrationStatusText"].stringValue ?? ""
        lastSyncedAtMs = value["lastSyncedAtMs"].int64Value ?? 0
        updatedAtMs = value["updatedAtMs"].int64Value ?? 0
        effectiveUsername = value["effectiveUsername"].stringValue ?? ""
        isServerStandardUser = value["isServerStandardUser"].boolValue ?? false
        isServerAdmin = value["isServerAdmin"].boolValue ?? false
        pendingInitialConnection = value["pendingInitialConnection"].boolValue ?? false
        pendingRemoteInfo = SyncRemoteDataInfo(value: value["pendingRemoteInfo"])
        clockSkewMs = value["clockSkewMs"].int64Value ?? 0
    }
}

public struct SyncProfileSaveInput: Sendable, Equatable {
    public var providerKind: SyncProviderKind?
    public var mode: SyncMode?
    public var endpoint: String?
    public var basePath: String?
    public var username: String?
    public var password: String?
    public var serverUsername: String?
    public var serverPassword: String?
    public var credentialsHidden: Bool?
    public var musicSyncMode: SyncMusicMode?
    public var novelFollowServer: Bool?
    public var reconnect: Bool?

    public init(
        providerKind: SyncProviderKind? = nil,
        mode: SyncMode? = nil,
        endpoint: String? = nil,
        basePath: String? = nil,
        username: String? = nil,
        password: String? = nil,
        serverUsername: String? = nil,
        serverPassword: String? = nil,
        credentialsHidden: Bool? = nil,
        musicSyncMode: SyncMusicMode? = nil,
        novelFollowServer: Bool? = nil,
        reconnect: Bool? = nil
    ) {
        self.providerKind = providerKind
        self.mode = mode
        self.endpoint = endpoint
        self.basePath = basePath
        self.username = username
        self.password = password
        self.serverUsername = serverUsername
        self.serverPassword = serverPassword
        self.credentialsHidden = credentialsHidden
        self.musicSyncMode = musicSyncMode
        self.novelFollowServer = novelFollowServer
        self.reconnect = reconnect
    }

    func toRuntimeObject() -> RuntimeObject {
        var obj: RuntimeObject = [:]
        if let providerKind { obj["providerKind"] = .string(providerKind.rawValue) }
        if let mode { obj["mode"] = .string(mode.rawValue) }
        if let endpoint { obj["endpoint"] = .string(endpoint) }
        if let basePath { obj["basePath"] = .string(basePath) }
        if let username { obj["username"] = .string(username) }
        if let password { obj["password"] = .string(password) }
        if let serverUsername { obj["serverUsername"] = .string(serverUsername) }
        if let serverPassword { obj["serverPassword"] = .string(serverPassword) }
        if let credentialsHidden { obj["credentialsHidden"] = .bool(credentialsHidden) }
        if let musicSyncMode { obj["musicSyncMode"] = .string(musicSyncMode.rawValue) }
        if let novelFollowServer { obj["novelFollowServer"] = .bool(novelFollowServer) }
        if let reconnect { obj["reconnect"] = .bool(reconnect) }
        return obj
    }
}

public struct SyncProfileSaveResult: Sendable, Equatable {
    public let saved: Bool
    public let enabled: Bool
    public let needsServerSetup: Bool
    public let canInitializeServer: Bool
    public let needsInitialResolution: Bool
    public let needsInitialUpload: Bool
    public let migrationPaused: Bool
    public let remoteInfo: SyncRemoteDataInfo?
    public let profile: SyncProfileDTO

    public init(
        saved: Bool,
        enabled: Bool,
        needsServerSetup: Bool,
        canInitializeServer: Bool,
        needsInitialResolution: Bool,
        needsInitialUpload: Bool,
        migrationPaused: Bool,
        remoteInfo: SyncRemoteDataInfo?,
        profile: SyncProfileDTO
    ) {
        self.saved = saved
        self.enabled = enabled
        self.needsServerSetup = needsServerSetup
        self.canInitializeServer = canInitializeServer
        self.needsInitialResolution = needsInitialResolution
        self.needsInitialUpload = needsInitialUpload
        self.migrationPaused = migrationPaused
        self.remoteInfo = remoteInfo
        self.profile = profile
    }

    init(value: RuntimeValue) {
        saved = value["saved"].boolValue ?? false
        enabled = value["enabled"].boolValue ?? false
        needsServerSetup = value["needsServerSetup"].boolValue ?? false
        canInitializeServer = value["canInitializeServer"].boolValue ?? true
        needsInitialResolution = value["needsInitialResolution"].boolValue ?? false
        needsInitialUpload = value["needsInitialUpload"].boolValue ?? false
        migrationPaused = value["migrationPaused"].boolValue ?? false
        remoteInfo = SyncRemoteDataInfo(value: value["remoteInfo"])
        profile = SyncProfileDTO(value: value["profile"])
    }
}

public struct SyncServerSetupResult: Sendable, Equatable {
    public let initialized: Bool
    public let needsInitialUpload: Bool
    public let profile: SyncProfileDTO

    init(value: RuntimeValue) {
        initialized = value["initialized"].boolValue ?? true
        needsInitialUpload = value["needsInitialUpload"].boolValue ?? false
        profile = SyncProfileDTO(value: value["profile"])
    }
}

public struct SyncUserDTO: Sendable, Equatable, Identifiable {
    public var id: String { username }
    public let userId: String?
    public let username: String
    public let role: String
    public let createdAtMs: Int64
    public let updatedAtMs: Int64

    public init(value: RuntimeValue) {
        userId = value["userId"].stringValue
        username = value["username"].stringValue ?? ""
        role = value["role"].stringValue ?? "user"
        createdAtMs = value["createdAtMs"].int64Value ?? 0
        updatedAtMs = value["updatedAtMs"].int64Value ?? 0
    }
}

public struct SyncConnectPackageExportResult: Sendable, Equatable {
    public let encrypted: Bool
    public let extensionName: String
    public let text: String

    init(value: RuntimeValue) {
        encrypted = value["encrypted"].boolValue ?? false
        extensionName = value["extension"].stringValue ?? ".mfsync.json"
        text = value["text"].stringValue ?? ""
    }
}

public struct SyncImportedPackageInfo: Sendable, Equatable {
    public let providerKind: SyncProviderKind
    public let mode: SyncMode
    public let endpoint: String
    public let basePath: String
    public let username: String
    public let serverUsername: String
    public let credentialsHidden: Bool
    public let needsPasswordInput: Bool
    public let musicSyncMode: SyncMusicMode
    public let novelFollowServer: Bool
    public let draftApplied: Bool

    init(value: RuntimeValue) {
        let imported = value["imported"]
        providerKind = imported["providerKind"].stringValue.flatMap(SyncProviderKind.init(rawValue:)) ?? .http
        mode = imported["mode"].stringValue.flatMap(SyncMode.init(rawValue:)) ?? .server
        endpoint = imported["endpoint"].stringValue ?? ""
        basePath = imported["basePath"].stringValue ?? ""
        username = imported["username"].stringValue ?? ""
        serverUsername = imported["serverUsername"].stringValue ?? ""
        credentialsHidden = imported["credentialsHidden"].boolValue ?? false
        needsPasswordInput = imported["needsPasswordInput"].boolValue ?? false
        let presets = imported["presets"]
        musicSyncMode = presets["musicSyncMode"].stringValue.flatMap(SyncMusicMode.init(rawValue:)) ?? .server
        novelFollowServer = presets["novelFollowServer"].boolValue ?? true
        draftApplied = value["draftApplied"].boolValue ?? false
    }
}

public struct SyncOutboxCandidateDTO: Sendable, Equatable {
    public let domain: String
    public let entityKey: String
    public let op: String
    public let seq: Int64
    public let availableAtMs: Int64
    public let updatedAtMs: Int64

    init(value: RuntimeValue) {
        domain = value["domain"].stringValue ?? ""
        entityKey = value["entityKey"].stringValue ?? ""
        op = value["op"].stringValue ?? "upsert"
        seq = value["seq"].int64Value ?? 0
        availableAtMs = value["availableAtMs"].int64Value ?? 0
        updatedAtMs = value["updatedAtMs"].int64Value ?? 0
    }
}

public struct SyncRecordDTO: Sendable, Equatable {
    public let domain: String
    public let entityKey: String
    public let op: String
    public let deleted: Bool
    public let payload: RuntimeValue
    public let clientUpdatedAtMs: Int64
    public let deviceId: String
    public let serverSeq: Int64
    public let maxSeqIncluded: Int64

    public init(value: RuntimeValue) {
        domain = value["domain"].stringValue ?? ""
        entityKey = value["entityKey"].stringValue ?? ""
        let rawOp = value["op"].stringValue
        let rawDeleted = value["deleted"].boolValue ?? (rawOp == "delete")
        deleted = rawDeleted
        op = rawOp ?? (rawDeleted ? "delete" : "upsert")
        payload = value["payload"]
        clientUpdatedAtMs = value["clientUpdatedAtMs"].int64Value ?? 0
        deviceId = value["deviceId"].stringValue ?? ""
        serverSeq = value["serverSeq"].int64Value ?? 0
        maxSeqIncluded = value["maxSeqIncluded"].int64Value ?? 0
    }
}

public struct SyncPendingNativeApplyDTO: Sendable, Equatable {
    public let mode: String
    public let fullReplace: Bool
    public let resetPeerCursors: Bool
    public let records: [SyncRecordDTO]
    public let events: [SyncRecordDTO]
    public let snapshotBaseSeq: Int64?
    public let nextSeq: Int64?
    public let nextPeerCursors: [String: Int64]?
    public let nextReplaceEpoch: Int64?

    init?(value: RuntimeValue) {
        guard value != .null, case .object = value else { return nil }
        mode = value["mode"].stringValue ?? "delta"
        fullReplace = value["fullReplace"].boolValue ?? false
        resetPeerCursors = value["resetPeerCursors"].boolValue ?? false
        records = (value["records"].arrayValue ?? []).map(SyncRecordDTO.init(value:))
        events = (value["events"].arrayValue ?? []).map(SyncRecordDTO.init(value:))
        snapshotBaseSeq = value["snapshotBaseSeq"].int64Value
        nextSeq = value["nextSeq"].int64Value
        if let peerObj = value["nextPeerCursors"].objectValue {
            var map: [String: Int64] = [:]
            for (k, v) in peerObj {
                if let seq = v.int64Value { map[k] = seq }
            }
            nextPeerCursors = map
        } else {
            nextPeerCursors = nil
        }
        nextReplaceEpoch = value["nextReplaceEpoch"].int64Value
    }
}

public struct SyncSharedConfigItemDTO: Sendable, Equatable {
    public let key: String
    public let sha256: String
    public let updatedAtMs: Int64
    public let updatedBy: String
    public let data: RuntimeValue

    init(value: RuntimeValue) {
        key = value["key"].stringValue ?? ""
        sha256 = value["sha256"].stringValue ?? ""
        updatedAtMs = value["updatedAtMs"].int64Value ?? 0
        updatedBy = value["updatedBy"].stringValue ?? ""
        data = value["data"]
    }
}

public struct SyncSharedMusicCookieDTO: Sendable, Equatable {
    public let ownerUsername: String
    public let platform: String
    public let accountId: String
    public let label: String
    public let cookie: String
    public let vipExpiresAtMs: Int64
    public let updatedAtMs: Int64

    public init(
        ownerUsername: String,
        platform: String,
        accountId: String,
        label: String,
        cookie: String,
        vipExpiresAtMs: Int64,
        updatedAtMs: Int64
    ) {
        self.ownerUsername = ownerUsername
        self.platform = platform
        self.accountId = accountId
        self.label = label
        self.cookie = cookie
        self.vipExpiresAtMs = vipExpiresAtMs
        self.updatedAtMs = updatedAtMs
    }

    public init(value: RuntimeValue) {
        ownerUsername = value["ownerUsername"].stringValue ?? ""
        platform = value["platform"].stringValue ?? ""
        accountId = value["accountId"].stringValue ?? ""
        label = value["label"].stringValue ?? ""
        cookie = value["cookie"].stringValue ?? ""
        vipExpiresAtMs = value["vipExpiresAtMs"].int64Value ?? 0
        updatedAtMs = value["updatedAtMs"].int64Value ?? 0
    }
}

public struct SyncSharedMusicCookiesPoolDTO: Sendable, Equatable {
    public let etag: String
    public let serverTimeMs: Int64
    public let cookies: [SyncSharedMusicCookieDTO]

    public init(etag: String = "", serverTimeMs: Int64 = 0, cookies: [SyncSharedMusicCookieDTO] = []) {
        self.etag = etag
        self.serverTimeMs = serverTimeMs
        self.cookies = cookies
    }

    init(value: RuntimeValue) {
        etag = value["etag"].stringValue ?? ""
        serverTimeMs = value["serverTimeMs"].int64Value ?? 0
        cookies = (value["cookies"].arrayValue ?? []).map(SyncSharedMusicCookieDTO.init(value:))
    }
}

public struct SyncQueueSlotDTO: Sendable, Equatable {
    public let platform: String
    public let deviceId: String
    public let isPlaying: Bool
    public let currentEntryId: String
    public let currentTrackTitle: String
    public let currentTrackArtist: String
    public let trackCount: Int
    public let sha256: String
    public let updatedAtMs: Int64
    public let payload: RuntimeValue

    public init?(value: RuntimeValue) {
        guard value != .null, case .object = value else { return nil }
        platform = value["platform"].stringValue ?? ""
        deviceId = value["deviceId"].stringValue ?? ""
        isPlaying = value["isPlaying"].boolValue ?? false
        currentEntryId = value["currentEntryId"].stringValue ?? ""
        currentTrackTitle = value["currentTrackTitle"].stringValue ?? ""
        currentTrackArtist = value["currentTrackArtist"].stringValue ?? ""
        trackCount = value["trackCount"].intValue ?? 0
        sha256 = value["sha256"].stringValue ?? ""
        updatedAtMs = value["updatedAtMs"].int64Value ?? 0
        payload = value["payload"]
    }
}

public struct SyncQueuesResponseDTO: Sendable, Equatable {
    public let notModified: Bool
    public let etag: String
    public let serverTimeMs: Int64
    public let clockSkewMs: Int64
    public let ios: SyncQueueSlotDTO?
    public let windows: SyncQueueSlotDTO?

    init(value: RuntimeValue) {
        notModified = value["notModified"].boolValue ?? false
        etag = value["etag"].stringValue ?? ""
        serverTimeMs = value["serverTimeMs"].int64Value ?? 0
        clockSkewMs = value["clockSkewMs"].int64Value ?? 0
        let queues = value["queues"]
        ios = SyncQueueSlotDTO(value: queues["ios"])
        windows = SyncQueueSlotDTO(value: queues["windows"])
    }
}

public struct SyncPartialErrorDTO: Sendable, Equatable {
    public let code: String
    public let message: String

    init?(value: RuntimeValue) {
        guard value != .null else { return nil }
        if let str = value.stringValue, !str.isEmpty {
            code = str
            message = str
            return
        }
        guard case .object = value else { return nil }
        let c = value["code"].stringValue ?? "SYNC_PARTIAL_FAILURE"
        let m = value["message"].stringValue ?? c
        code = c
        message = m
    }
}

public struct SyncPushExecuteResult: Sendable, Equatable {
    public let pushedCount: Int
    public let ackedCount: Int
    public let rejectedNative: [SyncRecordDTO]
    public let latestSeq: Int64
    public let serverTimeMs: Int64
    public let migrationPaused: Bool
    public let partialError: SyncPartialErrorDTO?

    init(value: RuntimeValue) {
        pushedCount = value["pushedCount"].intValue ?? 0
        ackedCount = value["ackedCount"].intValue ?? 0
        rejectedNative = (value["rejectedNative"].arrayValue ?? []).map(SyncRecordDTO.init(value:))
        latestSeq = value["latestSeq"].int64Value ?? 0
        serverTimeMs = value["serverTimeMs"].int64Value ?? 0
        migrationPaused = value["migrationPaused"].boolValue ?? false
        partialError = SyncPartialErrorDTO(value: value["partialError"])
    }
}

public struct SyncTriggerResult: Sendable, Equatable {
    public let enabled: Bool
    public let pendingInitialConnection: Bool
    public let migrationPaused: Bool
    public let migrationStatusText: String
    public let pendingNativeApply: SyncPendingNativeApplyDTO?
    public let pendingSharedApply: [SyncSharedConfigItemDTO]
    public let sharedCursors: [String: String]
    public let sharedMusicCookies: SyncSharedMusicCookiesPoolDTO
    public let pendingOutboxCandidates: [SyncOutboxCandidateDTO]
    public let serverTimeMs: Int64
    public let clockSkewMs: Int64

    init(value: RuntimeValue) {
        enabled = value["enabled"].boolValue ?? false
        pendingInitialConnection = value["pendingInitialConnection"].boolValue ?? false
        migrationPaused = value["migrationPaused"].boolValue ?? false
        migrationStatusText = value["migrationStatusText"].stringValue ?? ""
        pendingNativeApply = SyncPendingNativeApplyDTO(value: value["pendingNativeApply"])
        pendingSharedApply = (value["pendingSharedApply"].arrayValue ?? []).map(SyncSharedConfigItemDTO.init(value:))
        var cursors: [String: String] = [:]
        if let obj = value["sharedCursors"].objectValue {
            for (k, v) in obj { if let s = v.stringValue { cursors[k] = s } }
        }
        sharedCursors = cursors
        sharedMusicCookies = SyncSharedMusicCookiesPoolDTO(value: value["sharedMusicCookies"])
        pendingOutboxCandidates = (value["pendingOutboxCandidates"].arrayValue ?? []).map(SyncOutboxCandidateDTO.init(value:))
        serverTimeMs = value["serverTimeMs"].int64Value ?? 0
        clockSkewMs = value["clockSkewMs"].int64Value ?? 0
    }
}

public struct SyncResolveInitialResult: Sendable, Equatable {
    public let resolved: Bool
    public let strategy: String
    public let pendingNativeApply: SyncPendingNativeApplyDTO?
    public let pendingSharedApply: [SyncSharedConfigItemDTO]
    public let sharedCursors: [String: String]
    public let remoteOwnQueue: SyncQueueSlotDTO?
    public let sharedMusicCookies: SyncSharedMusicCookiesPoolDTO
    public let latestSeq: Int64
    public let replaceEpoch: Int64
    public let profile: SyncProfileDTO

    init(value: RuntimeValue) {
        resolved = value["resolved"].boolValue ?? false
        strategy = value["strategy"].stringValue ?? ""
        pendingNativeApply = SyncPendingNativeApplyDTO(value: value["pendingNativeApply"])
        pendingSharedApply = (value["pendingSharedApply"].arrayValue ?? []).map(SyncSharedConfigItemDTO.init(value:))
        var cursors: [String: String] = [:]
        if let obj = value["sharedCursors"].objectValue {
            for (k, v) in obj { if let s = v.stringValue { cursors[k] = s } }
        }
        sharedCursors = cursors
        remoteOwnQueue = SyncQueueSlotDTO(value: value["remoteOwnQueue"])
        sharedMusicCookies = SyncSharedMusicCookiesPoolDTO(value: value["sharedMusicCookies"])
        latestSeq = value["latestSeq"].int64Value ?? 0
        replaceEpoch = value["replaceEpoch"].int64Value ?? 0
        profile = SyncProfileDTO(value: value["profile"])
    }

    private init(
        resolved: Bool,
        strategy: String,
        pendingNativeApply: SyncPendingNativeApplyDTO?,
        pendingSharedApply: [SyncSharedConfigItemDTO],
        sharedCursors: [String: String],
        remoteOwnQueue: SyncQueueSlotDTO?,
        sharedMusicCookies: SyncSharedMusicCookiesPoolDTO,
        latestSeq: Int64,
        replaceEpoch: Int64,
        profile: SyncProfileDTO
    ) {
        self.resolved = resolved
        self.strategy = strategy
        self.pendingNativeApply = pendingNativeApply
        self.pendingSharedApply = pendingSharedApply
        self.sharedCursors = sharedCursors
        self.remoteOwnQueue = remoteOwnQueue
        self.sharedMusicCookies = sharedMusicCookies
        self.latestSeq = latestSeq
        self.replaceEpoch = replaceEpoch
        self.profile = profile
    }

    public func withProfile(_ profile: SyncProfileDTO) -> SyncResolveInitialResult {
        SyncResolveInitialResult(
            resolved: resolved,
            strategy: strategy,
            pendingNativeApply: pendingNativeApply,
            pendingSharedApply: pendingSharedApply,
            sharedCursors: sharedCursors,
            remoteOwnQueue: remoteOwnQueue,
            sharedMusicCookies: sharedMusicCookies,
            latestSeq: latestSeq,
            replaceEpoch: replaceEpoch,
            profile: profile
        )
    }
}

public struct SyncSubdirMigrateResult: Sendable, Equatable {
    public let toRoot: String
    public let profile: SyncProfileDTO

    init(value: RuntimeValue) {
        toRoot = value["toRoot"].stringValue ?? ""
        profile = SyncProfileDTO(value: value["profile"])
    }
}

/// Thin RPC client covering all 25 `/v1/sync/*` operations of `sync.runtime.v1`.
public final class SyncRuntimeClient: Sendable {
    private let connectionProvider: @Sendable () async throws -> RuntimeHTTPClient

    public init(connection: @escaping @Sendable () async throws -> RuntimeHTTPClient) {
        self.connectionProvider = connection
    }

    private func call(
        _ operation: String,
        _ parameters: RuntimeObject = [:],
        timeout: RuntimeCallTimeout = .seconds(60)
    ) async throws -> RuntimeValue {
        let client = try await connectionProvider()
        return try await client.call(module: .sync, operation: operation, parameters: .object(parameters), timeout: timeout)
    }

    // 1. sync.profile.get
    public func getProfile() async throws -> SyncProfileDTO {
        let res = try await call("profile.get", [:], timeout: .standard)
        return SyncProfileDTO(value: res["profile"])
    }

    // 2. sync.profile.save
    public func saveProfile(_ input: SyncProfileSaveInput) async throws -> SyncProfileSaveResult {
        let res = try await call("profile.save", input.toRuntimeObject(), timeout: .seconds(45))
        return SyncProfileSaveResult(value: res)
    }

    // 3. sync.server.setup
    public func setupServer(mode: SyncMode, username: String? = nil, password: String? = nil) async throws -> SyncServerSetupResult {
        var params: RuntimeObject = ["mode": .string(mode.rawValue)]
        if let username { params["username"] = .string(username) }
        if let password { params["password"] = .string(password) }
        let res = try await call("server.setup", params, timeout: .seconds(45))
        return SyncServerSetupResult(value: res)
    }

    // 4. sync.connect.resolveInitial
    public func resolveInitial(
        strategy: String,
        localRecords: [RuntimeValue] = [],
        localQueue: RuntimeObject? = nil
    ) async throws -> SyncResolveInitialResult {
        var params: RuntimeObject = ["strategy": .string(strategy)]
        if !localRecords.isEmpty {
            params["localRecords"] = .array(localRecords)
        }
        if let localQueue {
            params["localQueue"] = .object(localQueue)
        }
        let res = try await call("connect.resolveInitial", params, timeout: .seconds(120))
        return SyncResolveInitialResult(value: res)
    }

    // 5. sync.connect.cancelPending
    public func cancelPendingConnection() async throws -> SyncProfileDTO {
        let res = try await call("connect.cancelPending", [:], timeout: .standard)
        return SyncProfileDTO(value: res["profile"])
    }

    // 6. sync.password.change
    public func changePassword(oldPassword: String, newPassword: String) async throws {
        _ = try await call("password.change", [
            "oldPassword": .string(oldPassword),
            "newPassword": .string(newPassword),
        ], timeout: .standard)
    }

    // 7. sync.users.list
    public func listUsers() async throws -> [SyncUserDTO] {
        let res = try await call("users.list", [:], timeout: .standard)
        return (res["users"].arrayValue ?? []).map(SyncUserDTO.init(value:))
    }

    // 8. sync.users.create
    public func createUser(username: String, password: String, role: String = "user") async throws -> SyncUserDTO {
        let res = try await call("users.create", [
            "username": .string(username),
            "password": .string(password),
            "role": .string(role),
        ], timeout: .seconds(45))
        return SyncUserDTO(value: res["user"])
    }

    // 9. sync.users.update
    public func updateUser(username: String, password: String? = nil, role: String? = nil) async throws -> SyncUserDTO {
        var params: RuntimeObject = ["username": .string(username)]
        if let password, !password.isEmpty { params["password"] = .string(password) }
        if let role, !role.isEmpty { params["role"] = .string(role) }
        let res = try await call("users.update", params, timeout: .seconds(45))
        return SyncUserDTO(value: res["user"])
    }

    // 10. sync.users.delete
    public func deleteUser(username: String) async throws {
        _ = try await call("users.delete", ["username": .string(username)], timeout: .seconds(60))
    }

    // 11. sync.package.export
    public func exportPackage(
        username: String,
        password: String,
        musicSyncMode: SyncMusicMode,
        novelFollowServer: Bool
    ) async throws -> SyncConnectPackageExportResult {
        let res = try await call("package.export", [
            "username": .string(username),
            "password": .string(password),
            "presets": .object([
                "musicSyncMode": .string(musicSyncMode.rawValue),
                "novelFollowServer": .bool(novelFollowServer),
            ]),
        ], timeout: .standard)
        return SyncConnectPackageExportResult(value: res)
    }

    // 12. sync.package.import
    public func importPackage(text: String, applyDraft: Bool = true) async throws -> SyncImportedPackageInfo {
        let res = try await call("package.import", [
            "text": .string(text),
            "applyDraft": .bool(applyDraft),
        ], timeout: .standard)
        return SyncImportedPackageInfo(value: res)
    }

    // 13. sync.subdir.migrate
    public func migrateServerSubdir(newBasePath: String) async throws -> SyncSubdirMigrateResult {
        let res = try await call("subdir.migrate", ["newBasePath": .string(newBasePath)], timeout: .seconds(180))
        return SyncSubdirMigrateResult(value: res)
    }

    // 14. sync.push.prepare
    public func preparePush() async throws -> (candidates: [SyncOutboxCandidateDTO], nodeDomains: [String]) {
        let res = try await call("push.prepare", [:], timeout: .standard)
        let candidates = (res["candidates"].arrayValue ?? []).map(SyncOutboxCandidateDTO.init(value:))
        let nodeDomains = (res["nodeDomains"].arrayValue ?? []).compactMap(\.stringValue)
        return (candidates, nodeDomains)
    }

    // 15. sync.push.execute
    public func executePush(events: [RuntimeValue], includeNodeOutbox: Bool = true) async throws -> SyncPushExecuteResult {
        let res = try await call("push.execute", [
            "events": .array(events),
            "includeNodeOutbox": .bool(includeNodeOutbox),
        ], timeout: .seconds(90))
        return SyncPushExecuteResult(value: res)
    }

    // 16. sync.trigger
    public func trigger(includeShared: Bool = true, includeCookies: Bool = true) async throws -> SyncTriggerResult {
        let res = try await call("trigger", [
            "includeShared": .bool(includeShared),
            "includeCookies": .bool(includeCookies),
        ], timeout: .seconds(90))
        return SyncTriggerResult(value: res)
    }

    // 17. sync.pull.ack
    public func ackPull(
        nextSeq: Int64? = nil,
        nextPeerCursors: [String: Int64]? = nil,
        nextReplaceEpoch: Int64? = nil,
        resetPeerCursors: Bool = false,
        sharedCursors: [String: String]? = nil,
        finalizeInitial: Bool = false
    ) async throws {
        var params: RuntimeObject = [:]
        if let nextSeq { params["nextSeq"] = .number(Double(nextSeq)) }
        if let nextPeerCursors {
            var obj: RuntimeObject = [:]
            for (k, v) in nextPeerCursors { obj[k] = .number(Double(v)) }
            params["nextPeerCursors"] = .object(obj)
        }
        if let nextReplaceEpoch { params["nextReplaceEpoch"] = .number(Double(nextReplaceEpoch)) }
        if resetPeerCursors { params["resetPeerCursors"] = .bool(true) }
        if let sharedCursors {
            var obj: RuntimeObject = [:]
            for (k, v) in sharedCursors { obj[k] = .string(v) }
            params["sharedCursors"] = .object(obj)
        }
        if finalizeInitial { params["finalizeInitial"] = .bool(true) }
        _ = try await call("pull.ack", params, timeout: .standard)
    }

    // 18. sync.shared.config.get
    public func getSharedConfig(key: String) async throws -> RuntimeValue {
        try await call("shared.config.get", ["key": .string(key)], timeout: .standard)
    }

    // 19. sync.shared.config.publish
    public func publishSharedConfig(key: String, data: RuntimeValue, expectedSha256: String? = nil) async throws -> RuntimeValue {
        var params: RuntimeObject = [
            "key": .string(key),
            "data": data,
        ]
        if let expectedSha256 {
            params["expectedSha256"] = .string(expectedSha256)
        } else {
            params["expectedSha256"] = .null
        }
        return try await call("shared.config.publish", params, timeout: .seconds(45))
    }

    // 20. sync.shared.musicCookies.get
    public func getSharedMusicCookies() async throws -> SyncSharedMusicCookiesPoolDTO {
        let res = try await call("shared.musicCookies.get", [:], timeout: .standard)
        return SyncSharedMusicCookiesPoolDTO(value: res)
    }

    // 21. sync.shared.musicCookies.publish
    public func publishSharedMusicCookies(accounts: [RuntimeValue], updatedAtMs: Int64) async throws -> RuntimeValue {
        try await call("shared.musicCookies.publish", [
            "accounts": .array(accounts),
            "updatedAtMs": .number(Double(updatedAtMs)),
        ], timeout: .standard)
    }

    // 22. sync.queues.get
    public func getQueues(summaryOnly: Bool = false) async throws -> SyncQueuesResponseDTO {
        let res = try await call("queues.get", ["summaryOnly": .bool(summaryOnly)], timeout: .standard)
        return SyncQueuesResponseDTO(value: res)
    }

    // 23. sync.queues.put
    public func putQueue(
        platform: String = "ios",
        isPlaying: Bool,
        currentEntryId: String,
        currentTrackTitle: String,
        currentTrackArtist: String,
        trackCount: Int,
        updatedAtMs: Int64,
        payload: RuntimeValue
    ) async throws -> RuntimeValue {
        try await call("queues.put", [
            "platform": .string(platform),
            "isPlaying": .bool(isPlaying),
            "currentEntryId": .string(currentEntryId),
            "currentTrackTitle": .string(currentTrackTitle),
            "currentTrackArtist": .string(currentTrackArtist),
            "trackCount": .number(Double(trackCount)),
            "updatedAtMs": .number(Double(updatedAtMs)),
            "payload": payload,
        ], timeout: .standard)
    }

    // 24. sync.app.foreground
    public func setAppForeground(_ foreground: Bool) async throws {
        _ = try await call("app.foreground", ["foreground": .bool(foreground)], timeout: .standard)
    }

    // 25. sync.disconnect
    public func disconnect() async throws -> SyncProfileDTO {
        let res = try await call("disconnect", [:], timeout: .standard)
        return SyncProfileDTO(value: res["profile"])
    }
}
