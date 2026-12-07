import Foundation

public struct AudioFileValidationResult: Equatable, Sendable {
    public let duration: Double?
    public let sourceSampleRate: Int
    public let sourceChannels: Int
    public let decodedSourceFrames: Int64

    public init(duration: Double?, sourceSampleRate: Int, sourceChannels: Int, decodedSourceFrames: Int64) {
        self.duration = duration
        self.sourceSampleRate = sourceSampleRate
        self.sourceChannels = sourceChannels
        self.decodedSourceFrames = decodedSourceFrames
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
