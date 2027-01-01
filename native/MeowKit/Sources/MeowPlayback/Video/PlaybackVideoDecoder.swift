#if os(iOS) || os(macOS)
import Foundation
import CoreGraphics
import CoreImage
import MeowContracts
@preconcurrency import AVFoundation

@MainActor
public protocol PlaybackVideoOutput: AnyObject {
    func copyCurrentVideoFrame() -> CIImage?
    var volume: Float { get set }
    var rate: Float { get }
    var presentationViewObject: AnyObject { get }
    var displayLayer: AVSampleBufferDisplayLayer? { get }
    var playerLayer: AVPlayerLayer? { get }
    var onDisplayLayerChanged: (() -> Void)? { get set }
    func setVideoGravity(_ gravity: AVLayerVideoGravity)
    func setPictureInPictureActive(_ active: Bool)
}

/// The product coordinator owns admission and system media; the injected
/// platform adapter owns video decoding and native presentation.
public struct PlaybackVideoBufferPolicy: Equatable, Sendable {
    public let diskCacheEnabled: Bool
    public let memoryBufferBytes: Int64
    public let isPrewarm: Bool

    public init(diskCacheEnabled: Bool, memoryBufferBytes: Int64, isPrewarm: Bool = false) {
        self.diskCacheEnabled = diskCacheEnabled
        self.memoryBufferBytes = memoryBufferBytes
        self.isPrewarm = isPrewarm
    }

    public static let defaultDiskCached = Self(diskCacheEnabled: true, memoryBufferBytes: 256 * 1_048_576)
    public static let lightweightPrewarm = Self(diskCacheEnabled: false, memoryBufferBytes: 16 * 1_048_576, isPrewarm: true)
    public static let lightweightPrewarmDiskCached = Self(diskCacheEnabled: true, memoryBufferBytes: 8 * 1_048_576, isPrewarm: true)
}

@MainActor
public protocol PlaybackVideoDecoding: AnyObject {
    var engine: PlaybackVideoEngine { get }
    var chapters: [PlaybackVideoChapter] { get }
    var tracks: [PlaybackVideoTrack] { get }
    var output: any PlaybackVideoOutput { get }
    var position: Double { get }
    var bufferedPosition: Double { get }
    var isBuffering: Bool { get }
    var videoSize: CGSize { get }
    var videoFPS: Double { get }
    var engineVersion: String { get }
    var duration: Double? { get }
    var fileSizeBytes: Int64? { get }
    var seekable: Bool { get }
    var diagnostics: PlaybackVideoDiagnostics? { get }
    var onFailure: (@MainActor (Error) -> Void)? { get set }
    var onProgress: (@MainActor (Double) -> Void)? { get set }
    var onTransportRate: (@MainActor (Float) -> Void)? { get set }
    var onPlaybackIntent: (@MainActor (Bool) -> Void)? { get set }
    var onEnd: (@MainActor () -> Void)? { get set }
    func setBufferPolicy(_ policy: PlaybackVideoBufferPolicy)
    func prepare(url: URL, format: String?, clearKeys: [String: Data],
                 position: Double, headers: [String: String]) async throws
    func align(to position: Double) async throws
    func renderFirstVideoFrame() async throws
    func validateForCommit() throws
    func commit(rate: Float, volume: Float)
    func setBackgroundAudioOnly(_ enabled: Bool)
    func setBackgroundSuspended(_ suspended: Bool)
    func setRate(_ rate: Float) throws
    func seek(to position: Double) async throws -> Double
    func selectTrack(_ id: Int, kind: PlaybackVideoTrack.Kind) async throws
    func disableSubtitle() throws
    func cancel()
    func close() async
}

/// nil selects the user's configured engine; non-nil selects a specific engine
/// (used by explicit pre-commit fallback from Aether to KSPlayer).
public typealias PlaybackVideoDecoderFactory = @MainActor (_ engine: PlaybackVideoEngine?, _ bufferPolicy: PlaybackVideoBufferPolicy) throws -> any PlaybackVideoDecoding
#endif
