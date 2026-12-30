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

    func quality(for requested: String) throws -> String {
        guard duration.isFinite, duration > 0, sampleRate.isFinite, sampleRate > 0,
              decodedFrames > 0, channels > 0 else { throw NativeMusicAudioCacheFailure.miss }
        let canonical = MusicQualityPolicy.canonical(requested)
        if ["master", "spatial", "enhanced", "hires", "lossless"].contains(MusicQualityPolicy.group(canonical)) { return canonical }
        if lossless {
            return (bitDepth ?? 16) > 16 || sampleRate > 48_000 ? "flac24bit" : "flac"
        }
        let measured = bitrate.isFinite && bitrate > 0 ? bitrate : Double(decodedFrames) * Double(channels) * 16 / duration
        guard measured.isFinite, measured > 0 else { return canonical.isEmpty ? "128k" : canonical }
        return measured >= 256_000 ? "320k" : measured >= 160_000 ? "192k" : "128k"
    }
}

struct NativeMusicAudioCacheInspector: Sendable {
    static let supportedContainers: Set<String> = ["mp3", "flac", "m4a", "wav", "ogg", "audio"]

    let validator: any AudioFileValidating

    static func container(for codec: String) -> String {
        if codec.hasPrefix("mp3") { return "mp3" }
        if codec == "aac" || codec.hasPrefix("aac_") || codec == "alac" || codec.hasPrefix("alac_") { return "m4a" }
        if codec == "flac" { return "flac" }
        if codec == "opus" || codec == "vorbis" || codec == "ogg" { return "ogg" }
        if codec == "wav" || codec == "pcm" || codec.hasPrefix("pcm_") { return "wav" }
        return "audio"
    }

    func inspect(_ file: NativeMusicAudioCacheFile) async throws -> NativeMusicAudioCacheInspection {
        guard file.size > 0, file.size <= NativeMusicAudioCacheHTTPPolicy.maximumBytes else {
            throw NativeMusicAudioCacheFailure.miss
        }
        try file.checkCancellation()
        let stream = try await validator.validate(file, formatHint: nil)
        try file.checkCancellation()
        let codec = stream.codec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard stream.sourceSampleRate > 0, stream.sourceChannels > 0, stream.decodedSourceFrames > 0,
              !codec.isEmpty else { throw NativeMusicAudioCacheFailure.miss }
        let duration: Double
        if let reported = stream.duration, reported.isFinite, reported > 0 {
            duration = reported
        } else {
            duration = Double(stream.decodedSourceFrames) / Double(stream.sourceSampleRate)
        }
        guard duration.isFinite, duration > 0 else { throw NativeMusicAudioCacheFailure.miss }
        let bitrate = stream.bitrate > 0 ? Double(stream.bitrate) : Double(file.size) * 8 / duration
        guard bitrate.isFinite, bitrate > 0 else { throw NativeMusicAudioCacheFailure.miss }
        let container = Self.container(for: codec)
        return .init(container: container, codec: codec, duration: duration,
                     decodedFrames: stream.decodedSourceFrames, sampleRate: Double(stream.sourceSampleRate),
                     channels: stream.sourceChannels, bitrate: bitrate,
                     bitDepth: stream.bitDepth > 0 ? stream.bitDepth : nil, lossless: stream.lossless)
    }
}
