// SPDX-License-Identifier: GPL-3.0-only
// Identity/order semantics adapted from music-core (Apache-2.0 iWebPlus origins).
import Foundation
import CryptoKit
import MeowStorage
import MeowContracts
import MeowRuntime

public enum MusicServiceError: String, Error, Sendable, LocalizedError, CancellationErrorRepresentable {
    case invalidRequest = "INVALID_REQUEST", invalidResponse = "INVALID_RESPONSE", limit = "LIMIT"
    case cancelled = "CANCELLED", timeout = "TIMEOUT", closed = "CLOSED", busy = "BUSY"
    case unavailable = "UNAVAILABLE", accessUnavailable = "ACCESS_UNAVAILABLE", staleAccess = "STALE_ACCESS"
    case staleResult = "STALE_RESULT", staleRevision = "STALE_REVISION"
    case storageFailed = "STORAGE_FAILED", storageConflict = "STORAGE_CONFLICT"
    case storageSchemaMismatch = "STORAGE_SCHEMA_MISMATCH"
    case corruptStorage = "CORRUPT_STORAGE"
    case notFound = "NOT_FOUND"
    case sourceRequired = "SOURCE_REQUIRED", sourceUnavailable = "SOURCE_UNAVAILABLE", targetChanged = "TARGET_CHANGED"
    case qualityUnavailable = "QUALITY_UNAVAILABLE"
    case qualityDisabled = "QUALITY_DISABLED", upstreamFailed = "UPSTREAM_FAILED", upstreamInvalid = "UPSTREAM_INVALID"
    case authRequired = "AUTH_REQUIRED", verificationRequired = "VERIFICATION_REQUIRED", rateLimited = "RATE_LIMITED"
    case sessionExpired = "SESSION_EXPIRED"
    case deleteUnconfirmed = "DELETE_UNCONFIRMED", writeUnconfirmed = "WRITE_UNCONFIRMED"
    case incompletePage = "INCOMPLETE_PAGE", confirmationExpired = "CONFIRMATION_EXPIRED", createUnconfirmed = "CREATE_UNCONFIRMED"
    case pendingTargetDisabled = "PENDING_TARGET_DISABLED", accountRebindRequired = "ACCOUNT_REBIND_REQUIRED"
    case unsupported = "UNSUPPORTED", invalidMediaCandidate = "INVALID_MEDIA_CANDIDATE"
    case invalidImport = "INVALID_IMPORT", revisionConflict = "REVISION_CONFLICT"
    case nativeIDConflict = "NATIVE_ID_CONFLICT", songIDConflict = "SONG_ID_CONFLICT", favoritesProtected = "FAVORITES_PROTECTED"
    case lyricIdentityMismatch = "LYRIC_IDENTITY_MISMATCH", lyricSessionChanged = "LYRIC_SESSION_CHANGED"
    case invalidLyricResponse = "INVALID_LYRIC_RESPONSE", lyricFetchFailed = "LYRIC_FETCH_FAILED", lyricTimeout = "LYRIC_TIMEOUT"
    case resolutionFailed = "RESOLUTION_FAILED", resolutionTimeout = "RESOLUTION_TIMEOUT"
    case permissionDenied = "PERMISSION_DENIED", previewOnly = "PREVIEW_ONLY"
    case networkOffline = "NETWORK_OFFLINE", connectionFailed = "CONNECTION_FAILED"
    case requestRejected = "REQUEST_REJECTED", audioUnavailable = "AUDIO_UNAVAILABLE"
    case contentUnavailable = "CONTENT_UNAVAILABLE"
    case noCopyright = "NO_COPYRIGHT"
    case invalidScript = "INVALID_SCRIPT", insecureScriptURL = "INSECURE_SCRIPT_URL"
    case scriptDownloadFailed = "SCRIPT_DOWNLOAD_FAILED"
    case scriptFailed = "SCRIPT_FAILED", scriptRuntimeUnavailable = "SCRIPT_RUNTIME_UNAVAILABLE"
    case scriptCleanupFailed = "SCRIPT_CLEANUP_FAILED"
    case runtimeConnectionFailed = "RUNTIME_CONNECTION_FAILED", runtimeLaunchFailed = "RUNTIME_LAUNCH_FAILED"

    public var errorDescription: String? {
        switch self {
        case .cancelled: return "已取消"
        case .accessUnavailable, .staleAccess: return "音乐数据不可用"
        case .sourceRequired: return "未选择音源"
        case .sourceUnavailable: return "音源不可用"
        case .targetChanged, .staleResult, .staleRevision, .revisionConflict, .storageConflict: return "内容已更改"
        case .storageSchemaMismatch: return "本地数据结构不兼容"
        case .authRequired: return "未登录"
        case .sessionExpired: return "登录已失效，需要重新登录"
        case .permissionDenied: return "平台未授予此内容的访问或播放权限"
        case .previewOnly: return "平台当前仅提供试听，无法完整播放"
        case .networkOffline: return "网络已断开"
        case .connectionFailed: return "无法连接平台服务"
        case .requestRejected: return "平台拒绝了本次请求，原因尚未明确"
        case .audioUnavailable: return "平台未返回可播放地址，原因尚未明确"
        case .contentUnavailable: return "内容当前不可见或不可用"
        case .noCopyright: return "平台无版权，并无其他音源可用"
        case .verificationRequired: return "平台需要验证"
        case .deleteUnconfirmed: return "远端删除待确认"
        case .writeUnconfirmed: return "远端写入待确认"
        case .songIDConflict: return "歌曲来源身份冲突"
        case .incompletePage: return "平台歌单分页不完整"
        case .confirmationExpired: return "同步确认已过期，请重新预览"
        case .createUnconfirmed: return "远端新建歌单结果待确认"
        case .pendingTargetDisabled: return "待确认的同步目标当前未启用"
        case .accountRebindRequired: return "请先处理当前账号的歌单绑定"
        case .rateLimited: return "请求过于频繁"
        case .qualityDisabled, .qualityUnavailable: return "音质不可用"
        case .limit: return "超过大小限制"
        case .timeout, .lyricTimeout, .resolutionTimeout: return "请求超时"
        case .storageFailed: return "保存失败"
        case .corruptStorage: return "音乐数据损坏"
        case .invalidImport: return "曲库文件无效"
        case .favoritesProtected: return "收藏夹不可删除"
        case .notFound: return "内容不存在"
        case .busy: return "音乐服务忙"
        case .lyricIdentityMismatch, .lyricSessionChanged, .invalidLyricResponse, .lyricFetchFailed: return "歌词获取失败"
        case .invalidMediaCandidate, .resolutionFailed: return "播放地址获取失败"
        case .upstreamInvalid, .invalidResponse: return "平台响应格式异常"
        case .upstreamFailed: return "平台返回失败，原因尚未明确"
        case .unavailable: return "服务未能完成请求，原因尚未明确"
        case .invalidRequest: return "请求参数无效"
        case .closed: return "服务已关闭"
        case .unsupported: return "平台不支持此操作"
        case .invalidScript: return "音源脚本无效"
        case .insecureScriptURL: return "请输入有效的 .js 音源地址"
        case .scriptDownloadFailed: return "音源下载失败"
        case .scriptFailed: return "音源脚本运行失败"
        case .scriptRuntimeUnavailable: return "音源运行环境不可用"
        case .scriptCleanupFailed: return "音源运行资源未能完全释放"
        case .runtimeConnectionFailed: return "本地运行器连接中断"
        case .runtimeLaunchFailed: return "本地运行器启动失败"
        default: return "请求未完成（\(rawValue)）"
        }
    }

    public var isAuthenticationFailure: Bool { self == .authRequired || self == .sessionExpired }
    public var isCancellationError: Bool { self == .cancelled }
    public static func notification(_ error: Error) -> Self? {
        let failure = sanitized(error)
        return failure.isCancellationError ? nil : failure
    }

    public static func sanitized(_ error: Error) -> MusicServiceError {
        if error is CancellationError { return .cancelled }
        if error is NativeMusicAudioCacheFailure { return .audioUnavailable }
        if let error = error as? MusicSMSFailure { return error.reason }
        if error is MusicAccountCredentialError { return .invalidRequest }
        if let error = error as? RuntimeHTTPError {
            switch error {
            case .cancelled: return .cancelled
            case .timeout: return .timeout
            case .closed: return .closed
            case .connectionFailed: return .runtimeConnectionFailed
            case .invalidRequest: return .invalidRequest
            case .invalidResponse: return .invalidResponse
            case .remote(let code): return MusicServiceError(rawValue: code) ?? .unavailable
            }
        }
        if error is RuntimeLaunchError { return .runtimeLaunchFailed }
        if let error = error as? SQLiteStorageError {
            switch error {
            case .conflict: return .staleRevision
            case .invalidSchema: return .storageSchemaMismatch
            case .corrupt: return .corruptStorage
            case .closed: return .closed
            default: return .storageFailed
            }
        }
        if let error = error as? URLError {
            switch error.code {
            case .cancelled: return .cancelled
            case .timedOut: return .timeout
            case .notConnectedToInternet: return .networkOffline
            default: return .connectionFailed
            }
        }
        if let error = error as? MusicSourceDeclarationFailure { return error.failure }
        return error as? MusicServiceError ?? .unavailable
    }

    public func message(operation: String, platform: String? = nil,
                        diagnosticID: String? = nil) -> String {
        let context = [platform, operation].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        let detail = self == .authRequired
            ? "此操作需要登录对应平台"
            : errorDescription ?? rawValue
        let diagnostic = diagnosticID.flatMap { value -> String? in
            let bytes = value.utf8
            guard bytes.count == 8, bytes.allSatisfy({
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
            }) else { return nil }
            return value
        }
        return "\(context)：\(detail)" + (diagnostic.map { "（诊断 \($0)）" } ?? "")
    }
}

public struct MusicReference: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case library, queue }
    public let kind: Kind
    public let id: String
    public let occurrence: String?
    public init(kind: Kind, id: String, occurrence: String? = nil) { self.kind = kind; self.id = id; self.occurrence = occurrence }
}

public enum MusicPlatformID: String, Codable, CaseIterable, Sendable, Identifiable {
    case netease = "wy", qq = "tx", kugou = "kg", kuwo = "kw", migu = "mg"
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .netease: return "网易云音乐"
        case .qq: return "QQ 音乐"
        case .kugou: return "酷狗音乐"
        case .kuwo: return "酷我音乐"
        case .migu: return "咪咕音乐"
        }
    }
    public init(accountPlatform: MusicAccountPlatform) {
        switch accountPlatform {
        case .netease: self = .netease
        case .qq: self = .qq
        case .kugou: self = .kugou
        }
    }
}

public enum MusicAccountPlatform: String, Codable, CaseIterable, Sendable, Identifiable {
    case netease = "wy", qq = "tx", kugou = "kg"
    public var id: String { rawValue }
    public var title: String {
        switch self { case .netease: return "网易云音乐"; case .qq: return "QQ 音乐"; case .kugou: return "酷狗音乐" }
    }
}

public enum MusicArtworkURL {
    public static func normalized(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let parts = URLComponents(string: trimmed.replacingOccurrences(of: "{size}", with: "480")),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty else { return nil }
        return parts.url
    }
}

public struct MusicRecordingIdentity: Sendable {
    private static let whitespace = CharacterSet(charactersIn:
        "\u{0009}\u{000A}\u{000B}\u{000C}\u{000D}\u{0020}\u{0085}\u{00A0}\u{1680}" +
        "\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}" +
        "\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}")
    public let lookupKey: String?
    public let duration: Double?

    public init(title: String, artist: String, duration: Double, artistNames: [String]? = nil) {
        let name = Self.normalize(title)
        let names = (artistNames ?? [artist]).map(Self.normalize)
        if Self.known(name), !names.isEmpty, names.allSatisfy(Self.known) {
            let sorted = Set(names).sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
            let key: [String: Any] = ["title": name, "artists": sorted]
            let data = try! JSONSerialization.data(withJSONObject: key, options: [.sortedKeys, .withoutEscapingSlashes])
            lookupKey = String(decoding: data, as: UTF8.self)
        } else { lookupKey = nil }
        self.duration = duration.isFinite && duration > 0 ? duration : nil
    }
    public init(_ track: MusicSong) {
        self.init(title: track.title, artist: track.artistText, duration: track.baselineDuration ?? track.durationSeconds, artistNames: track.artists.isEmpty ? nil : track.artists)
    }
    public func matches(_ incoming: Self) -> Bool {
        guard let key = lookupKey, !key.isEmpty else { return false }
        return key == incoming.lookupKey
    }
    public static func normalize(_ value: String) -> String {
        let compatible = value.precomposedStringWithCompatibilityMapping
        var lowered = String.UnicodeScalarView()
        for scalar in compatible.unicodeScalars {
            lowered.append((65...90).contains(scalar.value) ? UnicodeScalar(scalar.value + 32)! : scalar)
        }
        return String(lowered).components(separatedBy: Self.whitespace)
            .filter { !$0.isEmpty }.joined(separator: " ")
    }
    private static let unknownNames: Set<String> = [
        "未知歌手", "未知歌曲", "unknown", "unknown artist", "unknown title"
    ]
    private static func known(_ text: String) -> Bool {
        !text.isEmpty && !unknownNames.contains(text)
    }
}

public func musicSHA256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
public func musicSHA256Hex(_ text: String) -> String { musicSHA256Hex(Data(text.utf8)) }
public enum MusicSongIdentity {
    public static func sourceKey(platform: String, songmid: String, hash: String? = nil, albumAudioID: String? = nil) throws -> String {
        guard MusicPlatformID(rawValue: platform) != nil, !songmid.isEmpty else { throw MusicServiceError.upstreamInvalid }
        let qualifier = platform == "kg" ? MusicRecordingIdentity.normalize(hash?.isEmpty == false ? hash! : albumAudioID ?? "") : ""
        return MusicWireCodec.canonicalStrings([platform, songmid, qualifier])
    }
    public static func matches(_ baseline: MusicSong, _ incoming: MusicSong) -> Bool {
        MusicRecordingIdentity(baseline).matches(MusicRecordingIdentity(incoming))
    }
}
public struct MusicSongSource: Equatable, Sendable, Identifiable {
    public var sourceKey: String
    public var platform: String
    public var musicInfo: SQLiteTreeValue
    public var extras: SQLiteTreeValue?
    public var id: String { sourceKey }
    public var identity: String { MusicWireCodec.exactID(MusicWireCodec.field("songmid", in: musicInfo)) }
    public var nativeID: String { identity }
    public var qualities: [String] {
        guard case .array(let rows)? = MusicWireCodec.field("types", in: musicInfo) else { return [] }
        return rows.compactMap { row in
            if case .text(let text) = row { return text }
            return MusicWireCodec.field("type", in: row).flatMap { if case .text(let text) = $0 { return text }; return nil }
        }
    }
    public var durationSeconds: Double {
        if let extras, let value = MusicWireCodec.field("duration", in: extras) {
            let duration = MusicWireCodec.numberValue(value)
            if duration > 0 { return duration }
        }
        return MusicWireCodec.numberValue(MusicWireCodec.field("duration", in: musicInfo))
    }
    public init(sourceKey: String, platform: String, musicInfo: SQLiteTreeValue, extras: SQLiteTreeValue? = nil) {
        self.sourceKey = sourceKey; self.platform = platform; self.musicInfo = musicInfo; self.extras = extras
    }
    public func text(_ name: String) -> String { MusicWireCodec.stringValue(MusicWireCodec.field(name, in: musicInfo)) }
    public func optionalText(_ name: String) -> String? {
        guard case .text(let text)? = MusicWireCodec.field(name, in: musicInfo) else { return nil }; return text
    }
}
public struct MusicSong: Equatable, Sendable, Identifiable {
    public var songID: String
    public var title: String
    public var artists: [String]
    public var artistText: String
    public var album: String
    public var durationSeconds: Double
    public var baselineDuration: Double?
    public var coverURL: URL?
    public var artworkSourceKey: String?
    public var artworkSourceImage: String?
    public var sources: [MusicSongSource]
    public var sourcePosition: Int?
    public var occurrenceID: String?
    public var ref: MusicReference { .init(kind: occurrenceID == nil ? .library : .queue, id: songID, occurrence: occurrenceID) }
    public var id: MusicReference { ref }
    public var primarySource: MusicSongSource? { sources.first }
    public var recording: MusicRecordingIdentity { .init(self) }
    public var platform: MusicPlatformID? { primarySource.flatMap { MusicPlatformID(rawValue: $0.platform) } }
    public init(songID: String = "", title: String = "", artists: [String] = [], artistText: String = "",
                album: String = "", durationSeconds: Double = 0, baselineDuration: Double? = nil, coverURL: URL? = nil,
                artworkSourceKey: String? = nil, artworkSourceImage: String? = nil, sources: [MusicSongSource] = [],
                sourcePosition: Int? = nil, occurrenceID: String? = nil) {
        self.songID = songID; self.title = title; self.artists = artists; self.artistText = artistText; self.album = album
        self.durationSeconds = durationSeconds; self.baselineDuration = baselineDuration; self.coverURL = coverURL
        self.artworkSourceKey = artworkSourceKey; self.artworkSourceImage = artworkSourceImage; self.sources = sources
        self.sourcePosition = sourcePosition; self.occurrenceID = occurrenceID
    }
}
public extension MusicPlatformID {
    var supportsSearch: Bool { true }
    var supportsLyrics: Bool { true }
    var supportsHome: Bool { self == .netease || self == .kugou }
    var accountPlatform: MusicAccountPlatform? { MusicAccountPlatform(rawValue: rawValue) }
}
