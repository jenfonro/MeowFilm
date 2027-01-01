import Foundation
import CoreGraphics
import MeowContracts
import MeowDebug
import MeowPlayback
import MeowAetherKernel

/// Explicit App composition, outside the music/shared dependency closure.
@MainActor
public func makePlaybackVideoDecoder(
    engine: PlaybackVideoEngine = .ksplayer,
    aetherLogHandler: (@Sendable (_ category: String, _ message: String) -> Void)? = nil,
    bufferPolicy: PlaybackVideoBufferPolicy = .defaultDiskCached
) throws -> any PlaybackVideoDecoding {
    if let aetherLogHandler {
        AetherVideoSession.setLogHandler(aetherLogHandler)
    }
    DebugRuntime.log(.filmPlayback, sub: "video.decoder", event: "create", level: .debug, data: .object([
        "engine": .string(engine.rawValue)
    ]))
    switch engine {
    case .ksplayer:
        return KSPlayerVideoSession(bufferPolicy: bufferPolicy)
    case .aether:
        return try AetherPlaybackVideoDecoderAdapter(bufferPolicy: bufferPolicy)
    }
}
