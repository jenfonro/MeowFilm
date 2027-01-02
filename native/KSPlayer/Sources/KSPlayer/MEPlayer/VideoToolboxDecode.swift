//
//  VideoToolboxDecode.swift
//  KSPlayer
//
//  Created by kintan on 2018/3/10.
//

import AVFoundation
import FFmpegKit
import Foundation
import Libavcodec
import Libavformat
import Libavutil
#if canImport(VideoToolbox)
import VideoToolbox

class VideoToolboxDecode: DecodeProtocol {
    private struct PacketMeta {
        let timestamp: Int64
        let duration: Int64
        let position: Int64
        let size: Int32
        let isKeyFrame: Bool
        let isDiscard: Bool
        let decodeGeneration: UInt64
        let epoch: UInt64
    }
    private struct Completion {
        let status: OSStatus
        let infoFlags: VTDecodeInfoFlags
        let imageBuffer: CVImageBuffer?
        let meta: PacketMeta
        let sampleBuffer: CMSampleBuffer
        let retryCount: Int
        let handler: (Result<MEFrame, Error>) -> Void
    }

    private var session: DecompressionSession
    private var sessionError: NSError?
    private let options: KSOptions
    private var startTime = Int64(0)
    private var lastPosition = Int64(0)
    private let completionCondition = NSCondition()
    private var completions = [Completion]()
    private var inFlight = 0
    private var sessionEpoch: UInt64 = 0
    private var isShutdown = false
    private var decodedPixelFormat = ""
    private var lastPixelFormatType: OSType?
    private var awaitingKeyFrameAfterRebuild = false

    var isHardwareDecoding: Bool { true }
    var hwDecodeFallback: Bool { false }
    var videoPixelFormat: String { decodedPixelFormat }

    init(options: KSOptions, session: DecompressionSession) {
        self.options = options
        self.session = session
    }

    func decodeFrame(from packet: Packet, completionHandler: @escaping (Result<MEFrame, Error>) -> Void) {
        drainCompletions()
        if awaitingKeyFrameAfterRebuild {
            guard packet.isKeyFrame else { return }
            awaitingKeyFrameAfterRebuild = false
        }
        if let sessionError { completionHandler(.failure(sessionError)); return }
        guard let corePacket = packet.corePacket?.pointee, let data = corePacket.data,
              corePacket.size > 0, corePacket.flags & AV_PKT_FLAG_CORRUPT == 0
        else { completionHandler(.failure(NSError(errorCode: .codecVideoSendPacket))); return }
        completionCondition.lock()
        while inFlight >= 16 && !isShutdown { completionCondition.wait() }
        guard !isShutdown else {
            completionCondition.unlock()
            completionHandler(.failure(NSError(errorCode: .codecVideoReceiveFrame)))
            return
        }
        let epoch = sessionEpoch
        inFlight += 1
        completionCondition.unlock()
        do {
            let pts = packet.cmtime
            let timing = CMSampleTimingInfo(duration: CMTime(value: packet.duration * Int64(packet.timebase.num), timescale: packet.timebase.den),
                                            presentationTimeStamp: pts, decodeTimeStamp: .invalid)
            let sampleBuffer = try session.formatDescription.getSampleBuffer(
                nalUnitHeaderLength: session.assetTrack.nalUnitHeaderLength, isAnnexB: session.assetTrack.isAnnexB,
                data: data, size: Int(corePacket.size), timing: timing)
            let meta = PacketMeta(timestamp: packet.timestamp, duration: corePacket.duration, position: packet.position,
                                  size: corePacket.size, isKeyFrame: packet.isKeyFrame,
                                  isDiscard: corePacket.flags & AV_PKT_FLAG_DISCARD != 0,
                                  decodeGeneration: packet.decodeGeneration, epoch: epoch)
            var flagOut = VTDecodeInfoFlags.frameDropped
            let status = VTDecompressionSessionDecodeFrame(session.decompressionSession, sampleBuffer: sampleBuffer,
                flags: [._EnableAsynchronousDecompression], infoFlagsOut: &flagOut) { [weak self] status, flags, image, _, _ in
                    guard let self else { return }
                    self.completionCondition.lock()
                    self.completions.append(Completion(status: status, infoFlags: flags, imageBuffer: image,
                                                       meta: meta, sampleBuffer: sampleBuffer, retryCount: 0,
                                                       handler: completionHandler))
                    self.inFlight -= 1
                    self.completionCondition.broadcast()
                    self.completionCondition.unlock()
                }
            if status != noErr {
                completionCondition.lock()
                inFlight -= 1
                completionCondition.broadcast()
                completionCondition.unlock()
                if (status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr), !isShutdown,
                   rebuildSession() {
                    if packet.isKeyFrame {
                        retry(Completion(status: status, infoFlags: flagOut, imageBuffer: nil, meta: meta,
                                     sampleBuffer: sampleBuffer, retryCount: 0, handler: completionHandler))
                    } else {
                        awaitingKeyFrameAfterRebuild = true
                    }
                } else {
                    completionHandler(.failure(NSError(errorCode: .codecVideoReceiveFrame, avErrorCode: status)))
                }
            } else {
                drainCompletions()
            }
        } catch {
            completionCondition.lock()
            inFlight -= 1
            completionCondition.broadcast()
            completionCondition.unlock()
            completionHandler(.failure(error))
        }
    }

    private func drainCompletions() {
        completionCondition.lock()
        let ready = completions
        completions.removeAll(keepingCapacity: true)
        let epoch = sessionEpoch
        completionCondition.unlock()
        for result in ready where result.meta.epoch == epoch {
            guard result.status == noErr else {
                if result.retryCount == 0,
                   (result.status == kVTInvalidSessionErr || result.status == kVTVideoDecoderMalfunctionErr),
                   !isShutdown, rebuildSession() {
                    if result.meta.isKeyFrame {
                        retry(result)
                    } else {
                        awaitingKeyFrameAfterRebuild = true
                    }
                    break
                }
                let error = NSError(errorCode: .codecVideoReceiveFrame, avErrorCode: result.status)
                sessionError = error
                result.handler(.failure(error))
                continue
            }
            if result.infoFlags.contains(.frameDropped) { continue }
            guard let imageBuffer = result.imageBuffer else {
                result.handler(.failure(NSError(errorCode: .codecVideoReceiveFrame)))
                continue
            }
            let pixelFormatType = CVPixelBufferGetPixelFormatType(imageBuffer)
            if lastPixelFormatType != pixelFormatType {
                lastPixelFormatType = pixelFormatType
                decodedPixelFormat = Self.fourCC(pixelFormatType)
            }
            if result.meta.isKeyFrame, result.meta.isDiscard, lastPosition > 0 {
                startTime = lastPosition - result.meta.timestamp
            }
            let frame = VideoVTBFrame(fps: session.assetTrack.nominalFrameRate, isDovi: session.assetTrack.dovi != nil)
            frame.corePixelBuffer = imageBuffer
            frame.decodeGeneration = result.meta.decodeGeneration
            frame.timebase = session.assetTrack.timebase
            frame.position = result.meta.position
            frame.timestamp = startTime + result.meta.timestamp
            frame.duration = result.meta.duration
            frame.size = result.meta.size
            lastPosition = max(lastPosition, frame.timestamp + frame.duration)
            result.handler(.success(frame))
        }
    }

    private func rebuildSession() -> Bool {
        completionCondition.lock()
        sessionEpoch &+= 1
        let old = session.decompressionSession
        completionCondition.unlock()
        _ = VTDecompressionSessionFinishDelayedFrames(old)
        _ = VTDecompressionSessionWaitForAsynchronousFrames(old)
        completionCondition.lock()
        completions.removeAll()
        inFlight = 0
        completionCondition.broadcast()
        completionCondition.unlock()
        VTDecompressionSessionInvalidate(old)
        guard let replacement = DecompressionSession(assetTrack: session.assetTrack, options: options) else { return false }
        session = replacement
        sessionError = nil
        awaitingKeyFrameAfterRebuild = false
        return true
    }

    private func retry(_ completion: Completion) {
        completionCondition.lock()
        guard !isShutdown else {
            completionCondition.unlock()
            completion.handler(.failure(NSError(errorCode: .codecVideoReceiveFrame)))
            return
        }
        let epoch = sessionEpoch
        inFlight += 1
        completionCondition.unlock()
        var flags = VTDecodeInfoFlags.frameDropped
        let status = VTDecompressionSessionDecodeFrame(session.decompressionSession, sampleBuffer: completion.sampleBuffer,
            flags: [._EnableAsynchronousDecompression], infoFlagsOut: &flags) { [weak self] status, infoFlags, image, _, _ in
                guard let self else { return }
                self.completionCondition.lock()
                self.completions.append(Completion(status: status, infoFlags: infoFlags, imageBuffer: image,
                                                   meta: PacketMeta(timestamp: completion.meta.timestamp,
                                                                    duration: completion.meta.duration,
                                                                    position: completion.meta.position,
                                                                    size: completion.meta.size,
                                                                    isKeyFrame: completion.meta.isKeyFrame,
                                                                    isDiscard: completion.meta.isDiscard,
                                                                    decodeGeneration: completion.meta.decodeGeneration,
                                                                    epoch: epoch), sampleBuffer: completion.sampleBuffer,
                                                   retryCount: completion.retryCount + 1, handler: completion.handler))
                self.inFlight -= 1
                self.completionCondition.broadcast()
                self.completionCondition.unlock()
            }
        if status != noErr {
            completionCondition.lock()
            inFlight -= 1
            completionCondition.broadcast()
            completionCondition.unlock()
            completion.handler(.failure(NSError(errorCode: .codecVideoReceiveFrame, avErrorCode: status)))
        }
    }

    func finish(from packet: Packet, completionHandler: @escaping (Result<MEFrame, Error>) -> Void) {
        let status = VTDecompressionSessionFinishDelayedFrames(session.decompressionSession)
        let waitStatus = VTDecompressionSessionWaitForAsynchronousFrames(session.decompressionSession)
        drainCompletions()
        if status != noErr || waitStatus != noErr {
            completionHandler(.failure(NSError(errorCode: .codecVideoReceiveFrame, avErrorCode: status != noErr ? status : waitStatus)))
        }
    }

    func doFlushCodec() {
        completionCondition.lock()
        sessionEpoch &+= 1
        let oldSession = session.decompressionSession
        completionCondition.unlock()
        _ = VTDecompressionSessionFinishDelayedFrames(oldSession)
        _ = VTDecompressionSessionWaitForAsynchronousFrames(oldSession)
        completionCondition.lock()
        completions.removeAll()
        inFlight = 0
        completionCondition.broadcast()
        completionCondition.unlock()
        VTDecompressionSessionInvalidate(oldSession)
        lastPosition = 0
        startTime = 0
        guard let replacement = DecompressionSession(assetTrack: session.assetTrack, options: options) else {
            sessionError = NSError(errorCode: session.assetTrack.requiresDolbyVision ? .unsupportedDolbyVision : .codecVideoReceiveFrame)
            return
        }
        session = replacement
        sessionError = nil
        awaitingKeyFrameAfterRebuild = false
    }

    func wake() {
        completionCondition.lock()
        isShutdown = true
        sessionEpoch &+= 1
        completionCondition.broadcast()
        completionCondition.unlock()
    }

    func shutdown() {
        wake()
        completionCondition.lock()
        let current = session.decompressionSession
        completionCondition.unlock()
        _ = VTDecompressionSessionFinishDelayedFrames(current)
        _ = VTDecompressionSessionWaitForAsynchronousFrames(current)
        completionCondition.lock()
        completions.removeAll()
        inFlight = 0
        completionCondition.broadcast()
        completionCondition.unlock()
        VTDecompressionSessionInvalidate(current)
    }

    private static func fourCC(_ value: OSType) -> String {
        let bytes = [UInt8((value >> 24) & 0xff), UInt8((value >> 16) & 0xff), UInt8((value >> 8) & 0xff), UInt8(value & 0xff)]
        return String(bytes: bytes, encoding: .ascii) ?? ""
    }

    func decode() { lastPosition = 0; startTime = 0 }
}

class DecompressionSession {
    fileprivate let formatDescription: CMFormatDescription
    fileprivate let decompressionSession: VTDecompressionSession
    fileprivate var assetTrack: FFmpegAssetTrack
    init?(assetTrack: FFmpegAssetTrack, options: KSOptions) {
        self.assetTrack = assetTrack
        guard let pixelFormatType = assetTrack.pixelFormatType, let formatDescription = assetTrack.formatDescription else {
            return nil
        }
        self.formatDescription = formatDescription
        #if os(macOS)
        VTRegisterProfessionalVideoWorkflowVideoDecoders()
        if #available(macOS 11.0, *) {
            VTRegisterSupplementalVideoDecoderIfAvailable(formatDescription.mediaSubType.rawValue)
        }
        #endif
//        VTDecompressionSessionCanAcceptFormatDescription(<#T##session: VTDecompressionSession##VTDecompressionSession#>, formatDescription: <#T##CMFormatDescription#>)
        let attributes: NSMutableDictionary = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormatType,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferWidthKey: assetTrack.codecpar.width,
            kCVPixelBufferHeightKey: assetTrack.codecpar.height,
            kCVPixelBufferIOSurfacePropertiesKey: NSDictionary(),
        ]
        var session: VTDecompressionSession?
        // swiftlint:disable line_length
        let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: formatDescription, decoderSpecification: CMFormatDescriptionGetExtensions(formatDescription), imageBufferAttributes: attributes, outputCallback: nil, decompressionSessionOut: &session)
        // swiftlint:enable line_length
        guard status == noErr, let decompressionSession = session else {
            return nil
        }
        if #available(iOS 14.0, tvOS 14.0, macOS 11.0, *) {
            let status = VTSessionSetProperty(decompressionSession, key: kVTDecompressionPropertyKey_PropagatePerFrameHDRDisplayMetadata,
                                             value: kCFBooleanTrue)
            if assetTrack.requiresDolbyVision, status != noErr {
                VTDecompressionSessionInvalidate(decompressionSession)
                return nil
            }
        }
        if !assetTrack.requiresDolbyVision, let destinationDynamicRange = options.availableDynamicRange(nil) {
            let pixelTransferProperties = [kVTPixelTransferPropertyKey_DestinationColorPrimaries: destinationDynamicRange.colorPrimaries,
                                           kVTPixelTransferPropertyKey_DestinationTransferFunction: destinationDynamicRange.transferFunction,
                                           kVTPixelTransferPropertyKey_DestinationYCbCrMatrix: destinationDynamicRange.yCbCrMatrix]
            VTSessionSetProperty(decompressionSession,
                                 key: kVTDecompressionPropertyKey_PixelTransferProperties,
                                 value: pixelTransferProperties as CFDictionary)
        }
        self.decompressionSession = decompressionSession
    }
}
#endif

extension CMFormatDescription {
    func getSampleBuffer(nalUnitHeaderLength: Int, isAnnexB: Bool, data: UnsafeMutablePointer<UInt8>, size: Int, timing: CMSampleTimingInfo) throws -> CMSampleBuffer {
        if isAnnexB {
            let units = try hevcAnnexBNALUnits(data: data, size: size)
            var context: UnsafeMutablePointer<AVIOContext>?
            let status = avio_open_dyn_buf(&context)
            guard status == 0 else {
                throw NSError(errorCode: .codecVideoSendPacket, avErrorCode: status)
            }
            // Preserve every NAL, including parameter sets, SEI and RPU.
            for unit in units {
                avio_wb32(context, UInt32(unit.count))
                avio_write(context, data + unit.lowerBound, Int32(unit.count))
            }
            var buffer: UnsafeMutablePointer<UInt8>?
            let count = avio_close_dyn_buf(context, &buffer)
            defer { av_free(buffer) }
            return try createSampleBuffer(data: buffer, size: Int(count), timing: timing)
        } else if nalUnitHeaderLength != 4 {
            guard (1 ... 3).contains(nalUnitHeaderLength) else { throw NSError(errorCode: .codecVideoSendPacket) }
            var ioContext: UnsafeMutablePointer<AVIOContext>?
            let status = avio_open_dyn_buf(&ioContext)
            if status == 0 {
                var nalSize: UInt32 = 0
                let end = data + size
                var nalStart = data
                while nalStart < end {
                    guard end - nalStart >= nalUnitHeaderLength else {
                        var buffer: UnsafeMutablePointer<UInt8>?
                        avio_close_dyn_buf(ioContext, &buffer)
                        av_free(buffer)
                        throw NSError(errorCode: .codecVideoSendPacket)
                    }
                    nalSize = 0
                    for i in 0 ..< nalUnitHeaderLength {
                        nalSize = nalSize << 8 | UInt32(nalStart[i])
                    }
                    nalStart += nalUnitHeaderLength
                    guard nalSize > 0, Int(nalSize) <= end - nalStart else {
                        var buffer: UnsafeMutablePointer<UInt8>?
                        avio_close_dyn_buf(ioContext, &buffer)
                        av_free(buffer)
                        throw NSError(errorCode: .codecVideoSendPacket)
                    }
                    avio_wb32(ioContext, nalSize)
                    avio_write(ioContext, nalStart, Int32(nalSize))
                    nalStart += Int(nalSize)
                }
                var demuxBuffer: UnsafeMutablePointer<UInt8>?
                let demuxSze = avio_close_dyn_buf(ioContext, &demuxBuffer)
                defer { av_free(demuxBuffer) }
                return try createSampleBuffer(data: demuxBuffer, size: Int(demuxSze), timing: timing)
            } else {
                throw NSError(errorCode: .codecVideoReceiveFrame, avErrorCode: status)
            }
        } else {
            return try createSampleBuffer(data: data, size: size, timing: timing)
        }
    }

    private func createSampleBuffer(data: UnsafeMutablePointer<UInt8>?, size: Int, timing: CMSampleTimingInfo) throws -> CMSampleBuffer {
        guard let data, size > 0 else { throw NSError(errorCode: .codecVideoSendPacket) }
        var blockBuffer: CMBlockBuffer?
        var sampleBuffer: CMSampleBuffer?
        // swiftlint:disable line_length
        var status = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: size, blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: size, flags: 0, blockBufferOut: &blockBuffer)
        if status == noErr, let blockBuffer {
            status = CMBlockBufferReplaceDataBytes(with: data, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: size)
        }
        if status == noErr {
            status = withUnsafePointer(to: timing) { timingPointer in
                CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, dataReady: true,
                    makeDataReadyCallback: nil, refcon: nil, formatDescription: self, sampleCount: 1,
                    sampleTimingEntryCount: 1, sampleTimingArray: timingPointer, sampleSizeEntryCount: 0,
                    sampleSizeArray: nil, sampleBufferOut: &sampleBuffer)
            }
            if let sampleBuffer {
                return sampleBuffer
            }
        }
        throw NSError(errorCode: .codecVideoReceiveFrame, avErrorCode: status)
        // swiftlint:enable line_length
    }
}

func hevcAnnexBNALUnits(data: UnsafePointer<UInt8>, size: Int) throws -> [Range<Int>] {
    var units = [Range<Int>]()
    var start: Int?
    var index = 2
    while index < size {
        if data[index] == 1, data[index - 1] == 0, data[index - 2] == 0 {
            var end = index - 2
            while end > 0, data[end - 1] == 0 { end -= 1 }
            if let start {
                guard end - start >= 2 else { throw NSError(errorCode: .codecVideoSendPacket) }
                units.append(start ..< end)
            } else if end != 0 {
                throw NSError(errorCode: .codecVideoSendPacket)
            }
            start = index + 1
            index += 3
        } else {
            index += 1
        }
    }
    var end = size
    while end > 0, data[end - 1] == 0 { end -= 1 }
    guard let start, end - start >= 2 else { throw NSError(errorCode: .codecVideoSendPacket) }
    units.append(start ..< end)
    return units
}

extension CMVideoCodecType {
    var avc: String {
        switch self {
        case kCMVideoCodecType_MPEG4Video:
            return "esds"
        case kCMVideoCodecType_H264:
            return "avcC"
        case kCMVideoCodecType_HEVC, kCMVideoCodecType_DolbyVisionHEVC:
            return "hvcC"
        case kCMVideoCodecType_VP9:
            return "vpcC"
        default: return "avcC"
        }
    }
}
