import Foundation

public protocol CancellationErrorRepresentable: Error {
    var isCancellationError: Bool { get }
}

public enum ContractError: Error, Equatable, LocalizedError {
    case invalidIdentifier
    case invalidInput
    case unsupportedVersion(Int)
    case invalidURL
    case capabilityUnavailable(String)
    case staleSession
    public var errorDescription: String? {
        switch self {
        case .invalidIdentifier: return "标识无效"
        case .invalidInput: return "输入参数无效"
        case .unsupportedVersion(let version): return "不支持的数据版本 \(version)"
        case .invalidURL: return "地址无效"
        case .capabilityUnavailable(let name): return "\(name)不可用"
        case .staleSession: return "会话已失效"
        }
    }
}

public struct PlaybackResource: Sendable, Equatable {
    public let id: String
    public let url: URL
    public let title: String
    public let headers: [String: String]
    public let startPosition: TimeInterval
    public let byteSource: (any PlaybackByteSource)?
    public init(id: String, url: URL, title: String, headers: [String: String] = [:], startPosition: TimeInterval = 0,
                byteSource: (any PlaybackByteSource)? = nil) throws {
        guard !id.isEmpty, ["https", "http", "file"].contains(url.scheme?.lowercased() ?? ""),
              startPosition.isFinite, startPosition >= 0 else {
            throw ContractError.invalidURL
        }
        self.id = id; self.url = url; self.title = title
        self.headers = headers; self.startPosition = startPosition
        self.byteSource = byteSource
    }
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.url == rhs.url && lhs.title == rhs.title &&
            lhs.headers == rhs.headers && lhs.startPosition == rhs.startPosition &&
            lhs.byteSource?.id == rhs.byteSource?.id
    }
}

public enum PlaybackPhase: String, Codable, Sendable {
    case idle, preparing, playing, paused, buffering, ended, failed
}

public struct PlaybackSnapshot: Sendable, Equatable {
    public var owner: String?
    public var resourceID: String?
    public var phase: PlaybackPhase
    public var duration: TimeInterval?
    public var error: String?
    public init(owner: String? = nil, resourceID: String? = nil, phase: PlaybackPhase = .idle,
                duration: TimeInterval? = nil, error: String? = nil) {
        self.owner = owner; self.resourceID = resourceID; self.phase = phase
        self.duration = duration; self.error = error
    }
}

public struct PlaybackProgress: Sendable, Equatable {
    public var position: TimeInterval
    public var bufferedPosition: TimeInterval?
    public var duration: TimeInterval?
    public init(position: TimeInterval = 0, bufferedPosition: TimeInterval? = nil, duration: TimeInterval? = nil) {
        self.position = position
        self.bufferedPosition = bufferedPosition
        self.duration = duration
    }
}
