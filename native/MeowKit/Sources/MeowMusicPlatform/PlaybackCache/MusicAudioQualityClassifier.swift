import Foundation
import MeowContracts
public enum MusicAudioQualityClassifier {
 public static func apply(existing: MusicAudioDelivery?, stream: AudioMeasuredStreamInfo, totalBytes: Int64? = nil, fallbackDuration: Double? = nil) -> MusicAudioDelivery? {
  let duration = stream.duration ?? fallbackDuration
  let bitrate = stream.bitrate > 0 ? Double(stream.bitrate) : ((totalBytes ?? 0) > 0 && (duration ?? 0) > 0 ? Double(totalBytes!) * 8.0 / duration! : 0)
  let technical = MusicAudioDelivery(quality: existing?.quality ?? "", evidence: existing?.evidence ?? .decodedStream, bitrate: bitrate > 0 ? bitrate : existing?.bitrate, sampleRate: stream.sampleRate > 0 ? Double(stream.sampleRate) : existing?.sampleRate, duration: duration ?? existing?.duration)
  if let existing, !existing.quality.isEmpty, existing.evidence == .officialResponse || existing.evidence == .decodedFile { return MusicAudioDelivery(quality: existing.quality, evidence: existing.evidence, bitrate: existing.bitrate ?? technical.bitrate, sampleRate: existing.sampleRate ?? technical.sampleRate, duration: existing.duration ?? technical.duration) }
  if stream.lossless && (8_000...384_000).contains(stream.sampleRate) && stream.channels >= 1 { return MusicAudioDelivery(quality: (stream.bitDepth > 16 || stream.sampleRate > 48_000) ? "flac24bit" : "flac", evidence: .decodedStream, bitrate: technical.bitrate, sampleRate: technical.sampleRate, duration: technical.duration) }
  if !stream.lossless && !stream.codec.isEmpty && bitrate > 0 { let q = bitrate >= 256_000 ? "320k" : bitrate >= 160_000 ? "192k" : "128k"; return MusicAudioDelivery(quality: q, evidence: .decodedStream, bitrate: technical.bitrate, sampleRate: technical.sampleRate, duration: technical.duration) }
  return existing ?? (technical.quality.isEmpty ? nil : technical)
 }
}
