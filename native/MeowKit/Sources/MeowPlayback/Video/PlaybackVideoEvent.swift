#if os(iOS) || os(macOS)
import Foundation
import CoreGraphics
import MeowContracts

public enum PlaybackVideoError: Error, Equatable, LocalizedError, Sendable {
    case invalidInput, cancelled, staleAttempt, inputFailed, unsupportedFormat
    case decodingFailed, outputFailed, seekFailed, timedOut, decryptionFailed
    case resourceReleaseFailed, pictureInPictureUnavailable, pictureInPictureFailed, urlExpired

    public var errorDescription: String? {
        switch self {
        case .invalidInput: return "视频输入无效"
        case .cancelled: return "视频操作已取消"
        case .staleAttempt: return "视频播放操作已失效"
        case .inputFailed: return "视频读取失败"
        case .unsupportedFormat: return "视频格式不受支持"
        case .decodingFailed: return "视频解码失败"
        case .outputFailed: return "视频输出失败"
        case .seekFailed: return "视频定位失败"
        case .timedOut: return "视频操作超时"
        case .decryptionFailed: return "视频解密失败"
        case .resourceReleaseFailed: return "视频资源释放失败"
        case .pictureInPictureUnavailable: return "画中画当前不可用"
        case .pictureInPictureFailed: return "画中画启动失败"
        case .urlExpired: return "上游视频已失效"
        }
    }
}

public enum PlaybackVideoPictureInPictureState: String, Equatable, Sendable {
    case unavailable, possible, starting, active, stopping, failed
}

/// Contains only identities and sanitized observations, never the media URL,
/// ClearKey material, HTTP headers or an FFmpeg/OS error description.
public struct PlaybackVideoEvent {
    public enum SystemOwnerEndReason: Equatable, Sendable { case stopped, failed, released }
    public enum Kind: Equatable, Sendable {
        case preparing, prepared, started, progress, paused, ended, failed, seekFailed, stopped
        case pictureInPictureChanged, externalIntentChanged
        case systemOwnerEnded(SystemOwnerEndReason)
    }
    public let attemptID: String
    public let nativeAttempt: PlayAttempt?
    public let kind: Kind
    public let snapshot: PlaybackSnapshot
    public let position: Double
    public let wantsPlayback: Bool
    public let error: PlaybackVideoError?
    public let pictureInPicture: PlaybackVideoPictureInPictureState
    public let engine: PlaybackVideoEngine
    public let chapters: [PlaybackVideoChapter]
    public let tracks: [PlaybackVideoTrack]
    public let bufferedPosition: Double
    public let isBuffering: Bool
    public let videoSize: CGSize
    public let videoFPS: Double
    public let engineVersion: String
    public let canSeek: Bool
    public let diagnostics: PlaybackVideoDiagnostics?
    public let fileSizeBytes: Int64?
}
#endif
