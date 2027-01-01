import Foundation
import Synchronization
import os
import MeowContracts

public struct MusicPlaybackPreferences: Equatable, Sendable {
    public var revision: Int = 0
    public var mode: MusicPlaybackMode = .loop
    public var requestQuality: String = "auto"
    public var qualityOrder: [String] = MusicQualityPolicy.groups
    public var qualityEnabled: [String] = MusicQualityPolicy.groups
    public var spatialOrder: [String] = MusicQualityPolicy.spatialTypes
    public var spatialEnabled: [String] = MusicQualityPolicy.spatialTypes
    public var lyricsEnabled = true
    public var showMainLyric = true
    public var showTranslation = true
    public var showRomanization = false
    public var officialSources: [MusicAccountPlatform] = MusicAccountPlatform.allCases
    public init() {}
    public func sourcePolicyMatches(_ other: MusicPlaybackPreferences) -> Bool {
        requestQuality == other.requestQuality && qualityOrder == other.qualityOrder &&
            qualityEnabled == other.qualityEnabled && spatialOrder == other.spatialOrder &&
            spatialEnabled == other.spatialEnabled && officialSources == other.officialSources
    }
}
public struct MusicSourceExclusion: Equatable, Sendable, Identifiable {
    public var exclusionID: String
    public var songID: String
    public var provider: String
    public var platform: String
    public var sourceKey: String?
    public var title: String
    public var artist: String
    public var providerName: String
    public var createdAt: Date
    public var id: String { exclusionID }
    public init(exclusionID: String, songID: String, provider: String, platform: String, sourceKey: String? = nil,
                title: String, artist: String, providerName: String = "", createdAt: Date) {
        self.exclusionID = exclusionID; self.songID = songID; self.provider = provider; self.platform = platform
        self.sourceKey = sourceKey; self.title = title; self.artist = artist; self.providerName = providerName; self.createdAt = createdAt
    }
    public static func providerID(_ id: String, platform: String) -> String {
        (id == "official" || id.hasPrefix("official:")) ? "official:" + platform : id
    }
}
public struct MusicLyricsResult: Sendable {
    public enum State: String, Sendable { case ready, none, disabled }
    public var songID: String = ""
    public var sourceKey: String = ""
    public var providerLabel: String = ""
    public var hasKaraoke: Bool { lines.contains { !$0.words.isEmpty } }
    public var occurrenceID: String = ""
    public var state: State = .ready
    public var text: String = ""
    public var translation: String = ""
    public var romanization: String = ""
    public var lines: [MusicLyricLine] = []
    public init(songID: String = "", sourceKey: String = "", providerLabel: String = "", occurrenceID: String = "", state: State = .ready,
                text: String = "", translation: String = "", romanization: String = "", lines: [MusicLyricLine] = []) {
        self.songID = songID; self.sourceKey = sourceKey; self.providerLabel = providerLabel; self.occurrenceID = occurrenceID; self.state = state
        self.text = text; self.translation = translation; self.romanization = romanization; self.lines = lines
    }
}
public enum MusicQualityPolicy {
    public static func canonical(_ value: String) -> String {
        [
            "standard": "128k",
            "higher": "192k",
            "exhigh": "320k",
            "lossless": "flac",
            "hires": "flac24bit",
            "jymaster": "master",
            "qq_master": "master",
            "viper_tape": "master",
            "qq_enhanced": "enhanced",
            "viper_clear": "enhanced"
        ][value] ?? value
    }
    public static let qualities = ["128k", "192k", "320k", "flac", "flac24bit", "master", "jyeffect", "dolby", "sky", "vivid"]
    public static let inspectionQualities = ["master", "dolby", "sky", "vivid", "jyeffect",
                                             "flac24bit", "flac", "320k", "192k", "128k"]
    public static let groups = ["master", "spatial", "enhanced", "hires", "lossless", "high", "standard"]
    public static let spatialTypes = ["dolby", "dts_x", "sony360", "sky", "vivid", "qq_atmos", "viper_atmos"]

    public static func cachePriority(requested: String, measured: String?, preferences: MusicPlaybackPreferences) -> Int {
        let raw = (measured.flatMap { $0.isEmpty ? nil : $0 }) ?? requested
        let quality = canonical(raw)
        guard !quality.isEmpty else { return 20_000 }
        let tier = group(quality)
        if preferences.qualityEnabled.contains(tier) {
            let order = preferences.qualityOrder + groups.filter { !preferences.qualityOrder.contains($0) }
            let groupIndex = order.firstIndex(of: tier) ?? order.count
            switch tier {
            case "spatial":
                if spatialTypes.contains(quality) {
                    if preferences.spatialEnabled.contains(quality) {
                        let spatialOrder = preferences.spatialOrder + spatialTypes.filter { !preferences.spatialOrder.contains($0) }
                        let subIndex = spatialOrder.firstIndex(of: quality) ?? spatialOrder.count
                        return groupIndex * 100 + subIndex
                    }
                } else if !preferences.spatialEnabled.isEmpty {
                    return groupIndex * 100 + spatialTypes.count
                }
            case "high":
                return groupIndex * 100 + (quality == "192k" ? 1 : 0)
            default:
                return groupIndex * 100
            }
        }
        if let fallbackIndex = inspectionQualities.firstIndex(of: quality) {
            return 10_000 + fallbackIndex
        }
        if let tierIndex = groups.firstIndex(of: tier) {
            return 15_000 + tierIndex
        }
        return 20_000
    }

    public static func group(_ quality: String) -> String {
        switch quality {
        case "master", "jymaster", "qq_master", "viper_tape":
            return "master"
        case "spatial", "dolby", "dts_x", "sony360", "sky", "vivid", "qq_atmos", "viper_atmos",
             "atmos", "atmos_plus", "atmos_2":
            return "spatial"
        case "enhanced", "jyeffect", "qq_enhanced", "viper_clear":
            return "enhanced"
        case "hires", "flac24bit":
            return "hires"
        case "lossless", "flac":
            return "lossless"
        case "high", "higher", "exhigh", "320k", "192k":
            return "high"
        case "standard", "128k":
            return "standard"
        default:
            return quality
        }
    }

    public static func levels(for category: String, state: MusicPlaybackPreferences) -> [String] {
        switch category {
        case "master": return ["master"]
        case "hires": return ["flac24bit"]
        case "lossless": return ["flac"]
        case "high": return ["320k", "192k"]
        case "standard": return ["128k"]
        case "enhanced": return ["jyeffect"]
        case "spatial":
            let spatialOrder = state.spatialOrder + state.spatialEnabled.filter { !state.spatialOrder.contains($0) }
            return spatialOrder.filter { qualities.contains($0) && state.spatialEnabled.contains($0) }
        default:
            return []
        }
    }

    public static func ordered(_ state: MusicPlaybackPreferences, automatic: Bool) -> [String] {
        let order = state.qualityOrder + groups.filter { !state.qualityOrder.contains($0) }
        let request = state.requestQuality
        let requestGroup = group(request)
        let start = (!automatic || request == "auto") ? 0 : (order.firstIndex(of: requestGroup) ?? 0)
        var result: [String] = []
        for tier in order.dropFirst(start) where state.qualityEnabled.contains(tier) {
            let tierLevels = levels(for: tier, state: state)
            if automatic, request != "auto", tier == requestGroup, tierLevels.contains(request) {
                result += tierLevels.drop(while: { $0 != request })
            } else {
                result += tierLevels
            }
        }
        return result
    }
}
public enum MusicQualityLabel {
    private static let symbols = [
        "standard": "SD", "128k": "SD", "192k": "HQ", "high": "HQ", "320k": "HQ",
        "lossless": "SQ", "flac": "SQ", "hires": "Hi-Res", "flac24bit": "Hi-Res",
        "master": "MASTER", "spatial": "SPATIAL", "enhanced": "HQ+"
    ]
    private static let names = [
        "auto": "自动",
        "128k": "标准", "192k": "较高", "320k": "高品质", "flac": "无损", "flac24bit": "Hi-Res",
        "standard": "标准", "high": "高品质", "lossless": "无损", "hires": "Hi-Res",
        "master": "母带", "spatial": "空间音频", "enhanced": "臻品", "jyeffect": "高清环绕声",
        "dolby": "杜比", "sky": "天空", "vivid": "Audio Vivid", "dts_x": "DTS:X",
        "sony360": "360 Reality Audio", "qq_atmos": "臻品全景声", "viper_atmos": "蝰蛇全景声"
    ]
    public static func badge(_ value: String) -> String {
        switch value {
        case "master": return "M"
        case "flac24bit", "hires": return "HR"
        case "flac", "lossless": return "SQ"
        case "320k", "high": return "HQ"
        case "192k": return "高"
        case "128k", "standard": return "标"
        case "dolby": return "DA"
        case "sky": return "空"
        case "jyeffect": return "环"
        case "enhanced", "vivid", "spatial", "qq_atmos", "viper_atmos": return "臻"
        default:
            let label = symbol(value)
            return label.isEmpty ? String(value.prefix(2)).uppercased() : label
        }
    }
    public static func symbol(_ value: String) -> String { symbols[value] ?? "" }
    public static func name(_ value: String) -> String { names[value] ?? value }
}

public enum MusicPlaybackMode: Int, Codable, CaseIterable, Sendable {
    case loop = 1, shuffle = 2, single = 3
    public var title: String {
        switch self { case .loop: return "列表循环"; case .shuffle: return "随机播放"; case .single: return "单曲循环" }
    }
    public var symbol: String {
        switch self { case .loop: return "repeat"; case .shuffle: return "shuffle"; case .single: return "repeat.1" }
    }
}

public struct MusicSettingsChange: Sendable {
    public let ifRevision: Int
    public var mode: MusicPlaybackMode?
    public var requestQuality: String?
    public var qualityEnabled: [String]?
    public var qualityOrder: [String]?
    public var spatialEnabled: [String]?
    public var spatialOrder: [String]?
    public var lyricsEnabled: Bool?
    public var showMainLyric: Bool?
    public var showTranslation: Bool?
    public var showRomanization: Bool?
    public var officialSources: [MusicAccountPlatform]?
    public init(ifRevision: Int, mode: MusicPlaybackMode? = nil, qualityEnabled: [String]? = nil,
                qualityOrder: [String]? = nil, spatialEnabled: [String]? = nil, spatialOrder: [String]? = nil,
                lyricsEnabled: Bool? = nil, showTranslation: Bool? = nil, showMainLyric: Bool? = nil, showRomanization: Bool? = nil,
                officialSources: [MusicAccountPlatform]? = nil, requestQuality: String? = nil) {
        self.requestQuality = requestQuality
        self.ifRevision = ifRevision; self.mode = mode; self.qualityEnabled = qualityEnabled; self.qualityOrder = qualityOrder
        self.spatialEnabled = spatialEnabled; self.spatialOrder = spatialOrder
        self.lyricsEnabled = lyricsEnabled; self.showTranslation = showTranslation
        self.showMainLyric = showMainLyric; self.showRomanization = showRomanization
        self.officialSources = officialSources
    }
}

public struct MusicPlaybackSelection: Codable, Equatable, Sendable {
    public let installationId: String
    public let generation: Int
    public let siteId: String
    public let sourceKey: String
    public let quality: String
    public let scriptIdentity: MusicScriptIdentity?
    public init(installationId: String, generation: Int, siteId: String, sourceKey: String, quality: String,
                scriptIdentity: MusicScriptIdentity? = nil) {
        self.installationId = installationId; self.generation = generation; self.siteId = siteId
        self.sourceKey = sourceKey; self.quality = quality
        self.scriptIdentity = scriptIdentity
    }
}

public struct MusicPlaybackOption: Codable, Equatable, Sendable, Identifiable {
    public let installationId: String
    public let generation: Int
    public let siteId: String
    public let sourceKey: String
    public let qualities: [String]
    public let title: String
    public let version: String
    public let contentHash: String
    public let revisionHash: String?
    public var id: String { installationId + ":" + siteId + ":" + sourceKey }
    public init(installationId: String, generation: Int, siteId: String, sourceKey: String,
                qualities: [String], title: String, version: String, contentHash: String, revisionHash: String? = nil) {
        self.installationId = installationId; self.generation = generation; self.siteId = siteId; self.sourceKey = sourceKey
        self.qualities = qualities; self.title = title; self.version = version; self.contentHash = contentHash
        self.revisionHash = revisionHash
    }
    public func selection(quality: String) -> MusicPlaybackSelection {
        MusicPlaybackSelection(installationId: installationId, generation: generation, siteId: siteId, sourceKey: sourceKey,
            quality: quality, scriptIdentity: revisionHash.map {
                .init(version: version, contentHash: contentHash, revisionHash: $0)
            })
    }
}

public struct MusicPlaybackCandidate: Sendable {
    public let attemptId: String
    public let occurrenceId: String
    public let resourceId: String
    public let url: URL
    public let headers: [String: String]
    public let title: String
    public let startPosition: Double
    public let requestedQuality: String
    public let resolvedSelection: MusicPlaybackSelection
    public let expiresAt: Double?
    public let fileAuthorization: MusicQueueAuthorization?
    public let playbackAuthorization: MusicQueueAuthorization?
    public let delivery: MusicAudioDelivery?
    public let byteSource: (any PlaybackByteSource)?
    public var isCachedAudio: Bool { fileAuthorization != nil }
    public init(attemptId: String, occurrenceId: String, resourceId: String, url: URL, headers: [String: String] = [:],
                title: String, startPosition: Double = 0, requestedQuality: String,
                resolvedSelection: MusicPlaybackSelection, expiresAt: Double? = nil,
                fileAuthorization: MusicQueueAuthorization? = nil, delivery: MusicAudioDelivery? = nil,
                playbackAuthorization: MusicQueueAuthorization? = nil,
                byteSource: (any PlaybackByteSource)? = nil) {
        self.attemptId = attemptId; self.occurrenceId = occurrenceId; self.resourceId = resourceId; self.url = url
        self.headers = headers; self.title = title; self.startPosition = startPosition
        self.requestedQuality = requestedQuality; self.expiresAt = expiresAt
        self.resolvedSelection = resolvedSelection
        self.fileAuthorization = fileAuthorization
        self.delivery = delivery; self.playbackAuthorization = playbackAuthorization
        self.byteSource = byteSource
    }
    public func resource() throws -> PlaybackResource {
        try fileAuthorization?.check()
        try playbackAuthorization?.check()
        return try PlaybackResource(id: resourceId, url: url, title: title, headers: headers, startPosition: startPosition,
                                    byteSource: byteSource)
    }
}

public struct MusicAudioDelivery: Codable, Sendable, Equatable {
    public enum Evidence: String, Codable, Sendable { case officialResponse, decodedFile, decodedStream }
    public let quality: String
    public let evidence: Evidence
    public let bitrate: Double?
    public let sampleRate: Double?
    public let duration: Double?
    public init(quality: String, evidence: Evidence, bitrate: Double? = nil,
                sampleRate: Double? = nil, duration: Double? = nil) {
        self.quality = quality; self.evidence = evidence
        self.bitrate = bitrate; self.sampleRate = sampleRate; self.duration = duration
    }
}

public struct MusicLyricWord: Codable, Equatable, Sendable {
    public let time: Double
    public let duration: Double
    public let text: String
    public init(time: Double, duration: Double, text: String) { self.time = time; self.duration = duration; self.text = text }
}

public struct MusicLyricLine: Codable, Equatable, Sendable, Identifiable {
    public let index: Int
    public let time: Double
    public let end: Double
    public let text: String
    public let translation: String
    public let romanization: String
    public let words: [MusicLyricWord]
    public var id: Int { index }
    public init(index: Int, time: Double, end: Double, text: String, translation: String = "",
                romanization: String = "", words: [MusicLyricWord] = []) {
        self.index = index; self.time = time; self.end = end; self.text = text; self.translation = translation
        self.romanization = romanization; self.words = words
    }
}

public enum MusicLyricTimeline {
    public static func activeIndex(lines: [MusicLyricLine], at time: Double, lead: Double = 0) -> Int? {
        let raw = time.isFinite ? max(0, time) : 0
        let value = raw + (lead.isFinite && lead > 0 ? lead : 0)
        var lo = 0, hi = lines.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if lines[mid].time <= value { lo = mid + 1 } else { hi = mid }
        }
        return lo > 0 ? lo - 1 : nil
    }
    public static func preview(lines: [MusicLyricLine], at time: Double) -> [MusicLyricLine] {
        guard !lines.isEmpty else { return [] }
        let active = activeIndex(lines: lines, at: time) ?? 0
        if lines.count <= 3 { return lines }
        let center = max(1, min(lines.count - 2, active))
        return Array(lines[(center - 1)...(center + 1)])
    }
}

public struct MusicChorusPoint: Codable, Sendable, Equatable {
    public let start: Double
    public let end: Double
    public init(start: Double, end: Double) { self.start = start; self.end = end }
    public func fits(recordingDuration: Double, actualDuration: Double) -> Bool {
        start.isFinite && end.isFinite && start >= 0 && end > start &&
        actualDuration.isFinite && actualDuration > 0 && end <= actualDuration
    }
}

public enum MusicSourceFailureClassifier {
    public static func mayTryAnother(_ failure: MusicServiceError) -> Bool {
        switch failure {
        case .qualityUnavailable, .sourceUnavailable, .unsupported, .upstreamFailed, .upstreamInvalid,
             .invalidMediaCandidate, .resolutionFailed, .resolutionTimeout, .timeout,
             .connectionFailed, .networkOffline, .scriptFailed, .scriptRuntimeUnavailable,
             .rateLimited, .busy, .requestRejected, .noCopyright:
            return true
        default: return false
        }
    }

    public static func isContentFailure(_ failure: MusicServiceError) -> Bool {
        switch failure {
        case .notFound, .contentUnavailable, .audioUnavailable, .permissionDenied, .previewOnly, .noCopyright:
            return true
        default: return false
        }
    }
}

public struct MusicSourceDeclarationFailure: Error, Sendable {
    public let failure: MusicServiceError
    public init(failure: MusicServiceError) { self.failure = failure }
}

public struct MusicRequestTrace: Sendable {
    public enum Phase: String, Sendable { case started, networkAttempt, completed, failed, cacheHit, cacheMiss, coalesced, cancelled }
    public enum Operation: String, Sendable {
        case publicAPI, accountAPI, playlist, audio, playback, search, browse, artwork, media, library, settings, queue
        public var title: String {
            switch self {
            case .audio, .playback: return "播放歌曲"
            case .search: return "搜索歌曲"
            case .playlist: return "歌单读取"
            case .browse, .publicAPI: return "音乐内容读取"
            case .accountAPI: return "平台账号请求"
            case .artwork: return "封面读取"
            case .media: return "音频读取"
            case .library: return "曲库操作"
            case .settings: return "保存设置"
            case .queue: return "播放队列操作"
            }
        }
    }
    @TaskLocal public static var current: MusicRequestTrace?
    public let id: String
    public let logicalID: String
    public let operation: Operation
    public let platform: MusicPlatformID?
    private let started = Date()

    public init(_ operation: Operation, platform: MusicPlatformID? = nil) {
        self.operation = operation; id = String(UUID().uuidString.prefix(8))
        self.platform = platform ?? Self.current?.platform
        logicalID = Self.current?.logicalID ?? id
    }

    public func record(_ phase: Phase, http: Int? = nil, code: Int? = nil, failure: MusicServiceError? = nil) {
        let elapsed = Int(min(86_400, max(0, Date().timeIntervalSince(started))) * 1000)
        Self.logger.info("id=\(id, privacy: .public) logical=\(logicalID, privacy: .public) op=\(operation.rawValue, privacy: .public) platform=\(platform?.rawValue ?? "-", privacy: .public) phase=\(phase.rawValue, privacy: .public) http=\(http ?? 0) code=\(code ?? 0) error=\(failure?.rawValue ?? "-", privacy: .public) ms=\(elapsed)")
    }

    private static let logger = Logger(subsystem: "dev.meowfilm.aggregate", category: "requests")

    public func failed(_ error: Error) {
        let failure = MusicServiceError.sanitized(error)
        record(failure == .cancelled ? .cancelled : .failed, failure: failure)
    }
}

public final class MusicQueueAuthorization: Sendable, CustomStringConvertible, CustomReflectable {
    private struct State {
        var active = true
        var observers: [UUID: AsyncStream<Void>.Continuation] = [:]
        var children: [UUID: @Sendable () -> Void] = [:]
    }
    private let state = Mutex(State())
    private let parent: MusicQueueAuthorization?
    private let parentRegistration = UUID()
    public init() { parent = nil }
    public init(parent: MusicQueueAuthorization) {
        self.parent = parent
        parent.addChild(parentRegistration) { [weak self] in self?.revoke() }
    }
    public var isActive: Bool { parent?.isActive != false && state.withLock { $0.active } }
    public func revoke() {
        let (observers, children) = state.withLock { value in
            value.active = false
            let result = (Array(value.observers.values), Array(value.children.values))
            value.observers.removeAll(); value.children.removeAll()
            return result
        }
        for cancel in children { cancel() }
        for observer in observers { observer.yield(Void()); observer.finish() }
    }
    private func addChild(_ id: UUID, revoke: @escaping @Sendable () -> Void) {
        let added = state.withLock { value in
            guard value.active else { return false }
            value.children[id] = revoke
            return true
        }
        if !added { revoke() }
    }
    private func removeChild(_ id: UUID) { state.withLock { $0.children.removeValue(forKey: id) } }
    public func revocations() -> AsyncStream<Void> {
        AsyncStream { continuation in
            let id = UUID()
            let added = state.withLock { value in
                guard value.active else { return false }
                value.observers[id] = continuation
                return true
            }
            if !added { continuation.yield(Void()); continuation.finish() }
            continuation.onTermination = { [weak self] _ in self?.removeObserver(id) }
        }
    }
    private func removeObserver(_ id: UUID) { state.withLock { $0.observers.removeValue(forKey: id) } }
    public func check() throws { guard isActive else { throw MusicServiceError.staleAccess } }
    public func register(_ id: UUID, cancel: @escaping @Sendable () -> Void) throws {
        try check()
        addChild(id, revoke: cancel)
    }
    public func remove(_ id: UUID) { removeChild(id) }
    public func perform<T>(_ operation: () throws -> T) throws -> T {
        if let parent { return try parent.perform { try performLocal(operation) } }
        return try performLocal(operation)
    }
    private func performLocal<T>(_ operation: () throws -> T) throws -> T {
        // Operations may check the same capability recursively (file commit).
        // The resource owner drains work before releasing it; do not hold the
        // state mutex across client code or synchronous POSIX I/O.
        try check()
        return try operation()
    }
    deinit { parent?.removeChild(parentRegistration) }
    public var description: String { "MusicQueueAuthorization" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

public struct MusicFMPreview: Sendable {
    public let artwork: URL?
    public let authorization: MusicQueueAuthorization
    public init(artwork: URL?, authorization: MusicQueueAuthorization) {
        self.artwork = artwork; self.authorization = authorization
    }
}

public struct MusicFMPlaybackSnapshot: Sendable, Equatable {
    public let id: UUID
    public let action: MusicHomeAction
    public let continueEnabled: Bool
    public let exhausted: Bool
    public let loading: Bool
    public let error: MusicServiceError?
    public let errorID: UUID?
    public init(id: UUID, action: MusicHomeAction, continueEnabled: Bool, loading: Bool, error: MusicServiceError?, errorID: UUID? = nil, exhausted: Bool = false) {
        self.id = id; self.action = action; self.continueEnabled = continueEnabled; self.exhausted = exhausted; self.loading = loading; self.error = error; self.errorID = errorID
    }
}

/// A revocable capability shared with synchronous playback I/O. Mutex protects
/// this actual cross-thread lifetime, never an account generation ticket.

public struct MusicSimilarHeartbeatContext: Sendable, Equatable, Codable {
    public let playlistID: String
    public let seedID: String
    public let count: Int
    public init(playlistID: String, seedID: String, count: Int = 0) {
        self.playlistID = playlistID; self.seedID = seedID; self.count = count
    }
}

public enum MusicSimilarModeRequest: Sendable, Equatable {
    case heartbeat(lastID: String?, fromHome: Bool, context: MusicSimilarHeartbeatContext?)
    case songRoaming(sourceIDs: [String])
    case artistRoaming(sourceIDs: [String])
    case songRecommendations(seedID: String, offset: Int)
}

public enum MusicSimilarModeProvider: String, Sendable, Codable {
    case heartbeat
    case songRoaming = "song-roaming"
    case artistRoaming = "artist-roaming"
    case queueRecommendations = "queue-recommendations"
}

public struct MusicSimilarModeCandidate: Sendable, Identifiable, Equatable {
    public let id: String
    public let song: MusicSong
    public init(id: String, song: MusicSong) { self.id = id; self.song = song }
}

public struct MusicSimilarModeBatch: Sendable, Identifiable, Equatable {
    public let id: String
    public let basedOn: MusicSong
    public let provider: MusicSimilarModeProvider
    public let entryIDs: [String]
    public init(id: String, basedOn: MusicSong, provider: MusicSimilarModeProvider, entryIDs: [String]) {
        self.id = id; self.basedOn = basedOn; self.provider = provider; self.entryIDs = entryIDs
    }
}

public struct MusicSimilarModeSnapshot: Sendable, Identifiable, Equatable {
    public enum Status: String, Sendable { case loading, ready, empty, error }
    public let id: UUID, active: Bool, status: Status, seed: MusicSong, seedEntryID: String?
    public let continueEnabled: Bool, exhausted: Bool, candidates: [MusicSimilarModeCandidate], batches: [MusicSimilarModeBatch]
    public let sourceIDs: [String], fromHome: Bool, provider: MusicSimilarModeProvider
    public let error: MusicServiceError?, errorID: UUID?, canRetry: Bool
    public init(id: UUID, active: Bool, status: Status, seed: MusicSong, seedEntryID: String?,
                continueEnabled: Bool, candidates: [MusicSimilarModeCandidate], batches: [MusicSimilarModeBatch],
                sourceIDs: [String], fromHome: Bool, provider: MusicSimilarModeProvider,
                error: MusicServiceError?, canRetry: Bool, errorID: UUID? = nil, exhausted: Bool = false) {
        self.id = id; self.active = active; self.status = status; self.seed = seed; self.seedEntryID = seedEntryID
        self.continueEnabled = continueEnabled; self.exhausted = exhausted; self.candidates = candidates; self.batches = batches
        self.sourceIDs = sourceIDs; self.fromHome = fromHome; self.provider = provider
        self.error = error; self.errorID = errorID; self.canRetry = canRetry
    }
}

public extension MusicSimilarModeSnapshot {
    var canRestoreQueue: Bool { active && (provider == .heartbeat || provider == .queueRecommendations) }
    var sourceTitle: String {
        switch provider {
        case .heartbeat: return "心动"
        case .songRoaming: return "相似歌曲"
        case .artistRoaming: return "相似艺人"
        case .queueRecommendations: return "推荐"
        }
    }
}

public enum MusicSimilarModeStart: Sendable, Equatable {
    case heartbeat
    case heartbeatSong(songID: String)
    case recommendations(occurrenceID: String, expectedRevision: Int)
    case currentHeartbeat(occurrenceID: String, expectedRevision: Int)
    case songRoaming(sourceIDs: [String], sourceName: String)
    case artistRoaming(sourceIDs: [String], sourceName: String)
}

public struct MusicSimilarModeResult: Sendable {
    public enum PlaybackAction: Sendable, Equatable {
        case keepCurrent
        case playCurrent
        case togglePlayback
        case restoreOnly
    }
    public let state: MusicQueueState
    public let action: PlaybackAction
    public init(state: MusicQueueState, action: PlaybackAction) { self.state = state; self.action = action }
}

public struct MusicQueueRecommendationSnapshot: Sendable, Identifiable, Equatable {
    public let id: UUID, status: MusicSimilarModeSnapshot.Status, currentEntryID: String
    public let active: Bool, continueEnabled: Bool, candidates: [MusicSimilarModeCandidate], exhausted: Bool
    public let error: MusicServiceError?, errorID: UUID?, canRetry: Bool
    public init(id: UUID, status: MusicSimilarModeSnapshot.Status, currentEntryID: String,
                continueEnabled: Bool, candidates: [MusicSimilarModeCandidate], exhausted: Bool,
                error: MusicServiceError?, canRetry: Bool, active: Bool = false, errorID: UUID? = nil) {
        self.id = id; self.status = status; self.currentEntryID = currentEntryID
        self.active = active; self.continueEnabled = continueEnabled; self.candidates = candidates
        self.exhausted = exhausted; self.error = error; self.errorID = errorID; self.canRetry = canRetry
    }
}

public struct MusicPlaybackFeedbackSample: Sendable {
    public enum Kind: Sendable, Equatable { case playing, progress, paused, unavailable, ended, failed, stopped }
    public let attemptID: String, occurrenceID: String, resourceID: String
    public let nativeAttemptID: UUID
    public let sequence: UInt64
    public let observedAt: TimeInterval, occurredAt: TimeInterval
    public let kind: Kind
    public let position: Double, duration: Double, rate: Double
    public let running: Bool, hasPlayed: Bool, discontinuity: Bool
    public let automatic: Bool?
    public let reason: MusicPlaybackFeedbackReport.Reason?
    public init(attemptID: String, occurrenceID: String, resourceID: String, nativeAttemptID: UUID,
                sequence: UInt64, observedAt: TimeInterval, kind: Kind, position: Double,
                duration: Double, rate: Double = 1, running: Bool, hasPlayed: Bool, discontinuity: Bool = false,
                automatic: Bool? = nil, occurredAt: TimeInterval = Date().timeIntervalSince1970,
                reason: MusicPlaybackFeedbackReport.Reason? = nil) {
        self.attemptID = attemptID; self.occurrenceID = occurrenceID; self.resourceID = resourceID
        self.nativeAttemptID = nativeAttemptID; self.sequence = sequence; self.observedAt = observedAt
        self.kind = kind; self.position = position; self.duration = duration; self.rate = rate
        self.running = running; self.hasPlayed = hasPlayed; self.discontinuity = discontinuity
        self.automatic = automatic; self.occurredAt = occurredAt; self.reason = reason
    }
}

public struct MusicPlaybackFeedbackOrigin: Sendable, Equatable {
    public enum Kind: String, Sendable { case song, search, playlist, album, daily, fm, similar, recommendations, heartbeat }
    public let kind: Kind
    public let platform: MusicPlatformID?
    public let sourceID: String, searchKeyword: String
    public let action: MusicHomeAction?
    public let seedIDs: [String]
    public init(kind: Kind, platform: MusicPlatformID? = nil, sourceID: String = "",
                searchKeyword: String = "", action: MusicHomeAction? = nil, seedIDs: [String] = []) {
        self.kind = kind; self.platform = platform; self.sourceID = sourceID
        self.searchKeyword = searchKeyword; self.action = action; self.seedIDs = seedIDs
    }
}

public struct MusicPlaybackFeedbackSetting: Sendable, Equatable {
    public let enabled: Bool
    public init(enabled: Bool = false) { self.enabled = enabled }
}

public struct MusicPlaybackFeedbackSettings: Sendable, Equatable {
    public let revision: Int
    public let platforms: [MusicAccountPlatform: MusicPlaybackFeedbackSetting]
    public init(revision: Int, platforms: [MusicAccountPlatform: MusicPlaybackFeedbackSetting]) {
        self.revision = revision; self.platforms = platforms
    }
}

public struct MusicPlaybackFeedbackTarget: Sendable, Equatable {
    public let platform: MusicAccountPlatform
    public let nativeID: String
    public let mixsongID: String?
    public let source: String, sourceID: String, algorithm: String
    public let automatic: Bool
    public let origin: MusicPlaybackFeedbackOrigin?
    public init(platform: MusicAccountPlatform, nativeID: String, mixsongID: String? = nil,
                source: String = "", sourceID: String = "", algorithm: String = "", automatic: Bool = false,
                origin: MusicPlaybackFeedbackOrigin? = nil) {
        self.platform = platform; self.nativeID = nativeID; self.mixsongID = mixsongID
        self.source = source; self.sourceID = sourceID; self.algorithm = algorithm; self.automatic = automatic
        self.origin = origin
    }
    public func isSameRecording(as other: Self) -> Bool {
        platform == other.platform && nativeID == other.nativeID && mixsongID == other.mixsongID
    }
}

public struct MusicPlaybackFeedbackReport: Sendable, Equatable {
    public enum Event: Sendable, Equatable { case start, end }
    public enum Reason: String, Sendable { case playend, interrupt, exception, ui }
    public let instanceID: UUID
    public let target: MusicPlaybackFeedbackTarget
    public let event: Event
    public let duration: Double, listened: Double, mediaListened: Double, position: Double, rate: Double
    public let startedAt: TimeInterval, occurredAt: TimeInterval
    public let reason: Reason?
    public init(instanceID: UUID, target: MusicPlaybackFeedbackTarget, event: Event, duration: Double,
                listened: Double, mediaListened: Double, position: Double, rate: Double, reason: Reason? = nil,
                startedAt: TimeInterval, occurredAt: TimeInterval) {
        self.instanceID = instanceID; self.target = target; self.event = event; self.duration = duration
        self.listened = listened; self.mediaListened = mediaListened; self.position = position
        self.rate = rate; self.reason = reason
        self.startedAt = startedAt; self.occurredAt = occurredAt
    }
}

public enum MusicPlaybackFeedbackReceipt: Sendable, Equatable {
    case registered
    case confirmed
    case unconfirmed
}

public struct MusicPlaybackFeedbackSession: Sendable, Equatable {
    public let id: UUID
    public let platform: MusicAccountPlatform
    public let registersLocally: Bool
    public init(id: UUID = UUID(), platform: MusicAccountPlatform, registersLocally: Bool) {
        self.id = id; self.platform = platform
        self.registersLocally = registersLocally
    }
}

public enum MusicLyricPriority: String, CaseIterable, Sendable {
    case karaoke, translation, romanization, origin
}

public struct MusicMetadataPreferences: Equatable, Sendable {
    public let revision: Int
    public let platforms: [MusicPlatformID]
    public let enabledPlatforms: Set<MusicPlatformID>
    public let lyricPriorityOrder: [MusicLyricPriority]

    public init(revision: Int, platforms: [MusicPlatformID],
                enabledPlatforms: Set<MusicPlatformID>, lyricPriorityOrder: [MusicLyricPriority] = MusicLyricPriority.allCases) {
        self.revision = revision; self.platforms = platforms
        self.enabledPlatforms = enabledPlatforms
        self.lyricPriorityOrder = lyricPriorityOrder
    }
}

public struct MusicMetadataPreferencesChange: Sendable {
    public let ifRevision: Int
    public let platforms: [MusicPlatformID]?
    public let enabledPlatforms: Set<MusicPlatformID>?
    public let lyricPriorityOrder: [MusicLyricPriority]?

    public init(ifRevision: Int, platforms: [MusicPlatformID]? = nil,
                enabledPlatforms: Set<MusicPlatformID>? = nil, lyricPriorityOrder: [MusicLyricPriority]? = nil) {
        self.ifRevision = ifRevision; self.platforms = platforms
        self.enabledPlatforms = enabledPlatforms
        self.lyricPriorityOrder = lyricPriorityOrder
    }
}

public struct MusicScriptCapability: Sendable, Equatable {
    public let siteID: String
    public let title: String
    public let actions: [String]
    public let qualities: [String]
    public init(siteID: String, title: String, actions: [String], qualities: [String]) {
        self.siteID = siteID; self.title = title; self.actions = actions; self.qualities = qualities
    }
}

public struct MusicScriptIdentity: Codable, Sendable, Equatable {
    public let version: String
    public let contentHash: String
    public let revisionHash: String
    public init(version: String, contentHash: String, revisionHash: String) {
        self.version = version; self.contentHash = contentHash; self.revisionHash = revisionHash
    }
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.version.utf8.elementsEqual(rhs.version.utf8) &&
            lhs.contentHash.utf8.elementsEqual(rhs.contentHash.utf8) &&
            lhs.revisionHash.utf8.elementsEqual(rhs.revisionHash.utf8)
    }
}

public struct MusicScriptSourceItem: Sendable, Equatable, Identifiable {
    public enum Origin: Sendable, Equatable { case file, network(host: String) }
    public enum State: String, Sendable, Equatable { case disabled, idle, starting, ready, failed }
    public let id: String
    public let name: String
    public let version: String
    public let author: String
    public let summary: String
    public let homepage: String
    public let origin: Origin
    public let networkURL: String?
    public let platforms: [MusicPlatformID]
    public let enabled: Bool
    public let state: State
    public let check: MusicScriptSourceCheck?
    public init(id: String, name: String, version: String, author: String = "", summary: String = "",
                homepage: String = "", origin: Origin, platforms: [MusicPlatformID],
                enabled: Bool, state: State, check: MusicScriptSourceCheck? = nil, networkURL: String? = nil) {
        self.id = id; self.name = name; self.version = version; self.author = author
        self.summary = summary; self.homepage = homepage; self.origin = origin
        self.platforms = platforms; self.enabled = enabled; self.state = state; self.check = check; self.networkURL = networkURL
    }
}

public struct MusicScriptSourceCheck: Sendable, Equatable {
    public let summary: String
    public let checkedAt: Date
    public let platforms: [String: String]
    public init(summary: String, checkedAt: Date, platforms: [String: String]) {
        self.summary = summary; self.checkedAt = checkedAt; self.platforms = platforms
    }
}

public struct MusicAudioFileCacheIdentity: Codable, Equatable, Sendable {
    public let scope: String
    public let songID: String
    public let sourceKey: String
    public let platform: String
    public let nativeID: String
    public let requestedQuality: String
    public let provider: String
    public var isOfficial: Bool { provider.hasPrefix("official:") }
    public var selection: MusicPlaybackSelection {
        .init(installationId: provider, generation: 0, siteId: platform, sourceKey: sourceKey, quality: requestedQuality)
    }
    public init(scope: String, songID: String, sourceKey: String, platform: String,
                nativeID: String, requestedQuality: String, provider: String) {
        self.scope = scope; self.songID = songID; self.sourceKey = sourceKey
        self.platform = platform; self.nativeID = nativeID
        self.requestedQuality = requestedQuality
        self.provider = provider
    }
}

public final class MusicAudioFileReadLease: Sendable {
    private let onRelease: Mutex<(@Sendable () -> Void)?>
    public init(onRelease: @escaping @Sendable () -> Void) { self.onRelease = Mutex(onRelease) }
    public func release() {
        let callback = onRelease.withLock { value in
            let current = value
            value = nil
            return current
        }
        callback?()
    }
    deinit { release() }
}

public struct MusicAudioFileCacheStats: Sendable, Equatable {
    public let entryCount: Int, totalDiskBytes: Int64, reservedBytes: Int64
    public let pendingDeleteCount: Int, pendingDeleteBytes: Int64
    public let activeReadLeases: Int, pendingCaptures: Int, capacityBytes: Int64, closed: Bool
    public init(entryCount: Int, totalDiskBytes: Int64, reservedBytes: Int64, pendingDeleteCount: Int,
                pendingDeleteBytes: Int64, activeReadLeases: Int, pendingCaptures: Int, capacityBytes: Int64, closed: Bool) {
        self.entryCount = entryCount; self.totalDiskBytes = totalDiskBytes; self.reservedBytes = reservedBytes
        self.pendingDeleteCount = pendingDeleteCount; self.pendingDeleteBytes = pendingDeleteBytes
        self.activeReadLeases = activeReadLeases; self.pendingCaptures = pendingCaptures
        self.capacityBytes = capacityBytes; self.closed = closed
    }
}

public struct MusicAudioFileCacheEntry: Sendable {
    public let identity: MusicAudioFileCacheIdentity
    public let fileURL: URL
    public let duration: Double
    public let measuredQuality: String
    public let expiresAt: Date
    public let readLease: MusicAudioFileReadLease?
    public let cacheKey: String
    public let quality: String
    public let fileSize: Int64
    public let lastPlayedAt: Date
    public let container: String
    public let codec: String
    public let decodedFrames: Int64
    public let sampleRate: Double
    public let channels: Int
    public let bitrate: Double
    public let bitDepth: Int?
    public let lossless: Bool
    public var version: String { fileURL.lastPathComponent }
    public init(identity: MusicAudioFileCacheIdentity, fileURL: URL, duration: Double,
                measuredQuality: String, expiresAt: Date, readLease: MusicAudioFileReadLease? = nil,
                cacheKey: String, fileSize: Int64, lastPlayedAt: Date, container: String, codec: String,
                decodedFrames: Int64, sampleRate: Double, channels: Int, bitrate: Double,
                bitDepth: Int?, lossless: Bool) {
        self.identity = identity; self.fileURL = fileURL; self.duration = duration
        self.measuredQuality = measuredQuality; self.expiresAt = expiresAt
        self.readLease = readLease
        self.cacheKey = cacheKey; self.quality = measuredQuality; self.fileSize = fileSize
        self.lastPlayedAt = lastPlayedAt; self.container = container; self.codec = codec
        self.decodedFrames = decodedFrames; self.sampleRate = sampleRate; self.channels = channels
        self.bitrate = bitrate; self.bitDepth = bitDepth; self.lossless = lossless
    }
}

public struct MusicAudioFilePlaybackRequest: Sendable {
    public let identity: MusicAudioFileCacheIdentity
    public let audio: MusicAudioDeliveryResult
    public let expectedDuration: Double
    public let authorization: MusicQueueAuthorization
    public let playbackAuthorization: MusicQueueAuthorization
    public init(identity: MusicAudioFileCacheIdentity, audio: MusicAudioDeliveryResult, expectedDuration: Double,
                authorization: MusicQueueAuthorization, playbackAuthorization: MusicQueueAuthorization) {
        self.identity = identity; self.audio = audio; self.expectedDuration = expectedDuration
        self.authorization = authorization; self.playbackAuthorization = playbackAuthorization
    }
}

public struct MusicNativeCacheScope: Sendable, Equatable {
    public let scope: String
    public let authorization: MusicQueueAuthorization

    public init(scope: String, authorization: MusicQueueAuthorization = MusicQueueAuthorization()) {
        self.scope = scope; self.authorization = authorization
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.scope == rhs.scope && lhs.authorization === rhs.authorization
    }
}

public enum MusicNativeCacheLifecycleEvent: Sendable, Equatable {
    case accountChanged
    case closed
}

public struct MusicAudioDeliveryResult: Sendable {
    public let url: URL
    public let headers: [String: String]
    public let expiresAt: Date?
    public let fileCachePolicy: Bool
    public let delivery: MusicAudioDelivery?
    public let duration: Double?
    public let playbackAuthorization: MusicQueueAuthorization?
    public init(url: URL, headers: [String: String] = [:], expiresAt: Date? = nil,
                fileCachePolicy: Bool = false, delivery: MusicAudioDelivery? = nil,
                playbackAuthorization: MusicQueueAuthorization? = nil, duration: Double? = nil) {
        self.url = url; self.headers = headers; self.expiresAt = expiresAt
        self.fileCachePolicy = fileCachePolicy
        self.delivery = delivery; self.playbackAuthorization = playbackAuthorization
        self.duration = duration ?? delivery?.duration
    }
}
