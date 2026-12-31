import Foundation

public struct AudioMeasuredStreamInfo: Equatable, Sendable {
    public let codec: String
    public let lossless: Bool
    public let sampleRate: Int
    public let bitDepth: Int
    public let channels: Int
    public let bitrate: Int64
    public let duration: Double?

    public static let empty = AudioMeasuredStreamInfo(
        codec: "",
        lossless: false,
        sampleRate: 0,
        bitDepth: 0,
        channels: 0,
        bitrate: 0,
        duration: nil
    )

    public init(
        codec: String,
        lossless: Bool,
        sampleRate: Int,
        bitDepth: Int,
        channels: Int,
        bitrate: Int64,
        duration: Double?
    ) {
        self.codec = codec
        self.lossless = lossless
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.channels = channels
        self.bitrate = bitrate
        self.duration = duration
    }
}
