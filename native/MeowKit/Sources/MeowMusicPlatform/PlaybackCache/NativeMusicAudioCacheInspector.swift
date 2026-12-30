import Foundation
import MeowContracts

struct NativeMusicAudioCacheInspection: Sendable {
    let container: String
    let codec: String
    let duration: Double
    let decodedFrames: Int64
    let sampleRate: Double
    let channels: Int
    let bitrate: Double
    let bitDepth: Int?
    let lossless: Bool

    static func supportedRequest(_ quality: String) -> Bool {
        ["128k", "192k", "320k", "flac", "flac24bit", "master", "jyeffect", "dolby", "sky", "vivid"]
            .contains(MusicQualityPolicy.canonical(quality))
    }

    func quality(for requested: String) throws -> String {
        guard Self.supportedRequest(requested), duration.isFinite, duration > 0,
              sampleRate.isFinite, sampleRate > 0, decodedFrames > 0,
              channels > 0, bitrate.isFinite, bitrate > 0 else { throw NativeMusicAudioCacheFailure.miss }
        if lossless { return (bitDepth ?? 16) > 16 || sampleRate > 48_000 ? "flac24bit" : "flac" }
        return bitrate >= 256_000 ? "320k" : bitrate >= 160_000 ? "192k" : "128k"
    }
}

struct NativeMusicAudioCacheInspector: Sendable {
    let validator: any AudioFileValidating

    func inspect(_ file: NativeMusicAudioCacheFile) async throws -> NativeMusicAudioCacheInspection {
        guard file.size > 0, file.size <= NativeMusicAudioCacheHTTPPolicy.maximumBytes else {
            throw NativeMusicAudioCacheFailure.miss
        }
        try file.checkCancellation()
        let stream = try await validator.validate(file, formatHint: nil)
        try file.checkCancellation()
        guard let duration = stream.duration, duration.isFinite, duration > 0,
              stream.sourceSampleRate > 0, stream.sourceChannels > 0, stream.decodedSourceFrames > 0,
              stream.bitrate > 0, !stream.codec.isEmpty else { throw NativeMusicAudioCacheFailure.miss }
        let codec = stream.codec.lowercased()
        let container = switch codec {
        case "mp3": "mp3"
        case "aac", "alac": "m4a"
        case "flac": "flac"
        case "opus": "ogg"
        case "vorbis": "ogg"
        case "pcm", "wav": "wav"
        default: codec
        }
        return .init(container: container, codec: codec, duration: duration,
                     decodedFrames: stream.decodedSourceFrames, sampleRate: Double(stream.sourceSampleRate),
                     channels: stream.sourceChannels, bitrate: Double(stream.bitrate),
                     bitDepth: stream.bitDepth > 0 ? stream.bitDepth : nil, lossless: stream.lossless)
    }
}
