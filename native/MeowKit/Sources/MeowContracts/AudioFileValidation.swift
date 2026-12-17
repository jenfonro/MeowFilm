import Foundation
public struct AudioMeasuredStreamInfo: Equatable, Sendable {
 public let codec: String; public let lossless: Bool; public let sampleRate: Int; public let bitDepth: Int; public let channels: Int; public let bitrate: Int64; public let duration: Double?
 public static let empty = AudioMeasuredStreamInfo(codec: "", lossless: false, sampleRate: 0, bitDepth: 0, channels: 0, bitrate: 0, duration: nil)
 public init(codec: String, lossless: Bool, sampleRate: Int, bitDepth: Int, channels: Int, bitrate: Int64, duration: Double?) { self.codec=codec; self.lossless=lossless; self.sampleRate=sampleRate; self.bitDepth=bitDepth; self.channels=channels; self.bitrate=bitrate; self.duration=duration }
}

public struct AudioFileValidationResult: Equatable, Sendable {
    public let duration: Double?
    public let sourceSampleRate: Int
    public let sourceChannels: Int
    public let decodedSourceFrames: Int64
    public let codec: String; public let lossless: Bool; public let bitDepth: Int; public let bitrate: Int64

    public init(duration: Double?, sourceSampleRate: Int, sourceChannels: Int, decodedSourceFrames: Int64, codec: String = "", lossless: Bool = false, bitDepth: Int = 0, bitrate: Int64 = 0) {
        self.duration = duration
        self.sourceSampleRate = sourceSampleRate
        self.sourceChannels = sourceChannels
        self.decodedSourceFrames = decodedSourceFrames
        self.codec=codec; self.lossless=lossless; self.bitDepth=bitDepth; self.bitrate=bitrate
    }
}

public protocol AudioRandomAccessSource: AnyObject, Sendable {
    var size: Int64 { get }
    func checkCancellation() throws
    func read(offset: Int64, into buffer: UnsafeMutableRawPointer?, count: Int) throws -> Int
}

public protocol AudioFileValidating: Sendable {
    func validate(_ source: any AudioRandomAccessSource, formatHint: String?) async throws -> AudioFileValidationResult
}
