import Foundation
import MeowContracts

public struct AudioFileValidator: AudioFileValidating, Sendable {
    public init() {}

    public func validate(_ source: any AudioRandomAccessSource, formatHint: String?) async throws -> AudioFileValidationResult {
        let adapter = AudioValidationInput(source: source, formatHint: formatHint)
        let decoder = AudioDecoder(input: adapter)
        do {
            let info = try await decoder.validateToEOF()
            try await decoder.close()
            return AudioFileValidationResult(
                duration: info.duration,
                sourceSampleRate: info.sourceSampleRate,
                sourceChannels: info.sourceChannels,
                decodedSourceFrames: info.decodedSourceFrames
                , codec: info.codec, lossless: info.lossless, bitDepth: info.bitDepth, bitrate: info.bitrate
            )
        } catch {
            try? await decoder.close()
            throw error
        }
    }
}

/// The source owns its pinned descriptor; this adapter owns only the decoder cursor.
private final class AudioValidationInput: AudioByteInput, @unchecked Sendable {
    let formatHint: String?
    let loopbackRoot: String? = nil
    private let source: any AudioRandomAccessSource
    private let lock = NSLock()
    private var cancelled = false
    private var closed = false
    private var position: Int64 = 0

    init(source: any AudioRandomAccessSource, formatHint: String?) {
        self.source = source
        self.formatHint = formatHint
    }

    var isReadCancelled: Bool { lock.withLock { cancelled || closed } }

    func read(maximumBytes: Int) throws -> Data {
        guard !isReadCancelled else { throw CancellationError() }
        try source.checkCancellation()
        let count = Int(min(Int64(maximumBytes), source.size - position))
        guard count > 0 else { return Data() }
        var bytes = Data(count: count)
        let actual = try bytes.withUnsafeMutableBytes {
            try source.read(offset: position, into: $0.baseAddress, count: count)
        }
        if actual < count { bytes.removeSubrange(actual..<count) }
        position += Int64(actual)
        return bytes
    }

    func seek(_ request: AudioByteSeek) throws -> Int64 {
        guard !isReadCancelled else { throw CancellationError() }
        try source.checkCancellation()
        switch request {
        case .size: return source.size
        case .offset(let offset, let origin):
            let base: Int64
            switch origin {
            case .start: base = 0
            case .current: base = position
            case .end: base = source.size
            }
            let (target, overflow) = base.addingReportingOverflow(offset)
            guard !overflow, target >= 0, target <= source.size else { throw AudioCoreError.seekFailed }
            position = target
            return target
        }
    }

    func cancelReads() { lock.withLock { cancelled = true } }
    func resumeReads() { lock.withLock { if !closed { cancelled = false } } }
    func close() async throws { lock.withLock { closed = true } }
}
