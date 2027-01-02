//
//  Decoder.swift
//  KSPlayer
//
//  Created by kintan on 2018/3/9.
//
import AVFoundation
import CoreMedia
import Libavformat
import os

protocol PlayerItemTrackProtocol: CapacityProtocol, AnyObject {
    init(mediaType: AVFoundation.AVMediaType, frameCapacity: UInt8, options: KSOptions)
    // 是否无缝循环
    var isLoopModel: Bool { get set }
    var isEndOfFile: Bool { get set }
    var delegate: CodecCapacityDelegate? { get set }
    var bufferedEndTime: TimeInterval? { get }
    var isHardwareDecoding: Bool { get }
    var hwDecodeFallback: Bool { get }
    var videoPixelFormat: String { get }
    func decode()
    func seek(time: TimeInterval, generation: UInt64)
    func canSeekInBuffer(to targetSeconds: TimeInterval) -> Bool
    func seekInBuffer(to targetSeconds: TimeInterval) -> Bool
    func putPacket(packet: Packet)
    func setDecodingPaused(_ paused: Bool)
    func markDecoderForReleaseOnFlush()
//    func getOutputRender<Frame: ObjectQueueItem>(where predicate: ((Frame) -> Bool)?) -> Frame?
    func shutdown()
    func shutdownAndWait()
}

private struct VideoDecodeMetrics: Sendable, Equatable {
    var isHardwareDecoding = false
    var hwDecodeFallback = false
    var videoPixelFormat = ""
}

class SyncPlayerItemTrack<Frame: MEFrame>: PlayerItemTrackProtocol, CustomStringConvertible {
    private var _seekTime = 0.0
    var seekTime: TimeInterval {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _seekTime }
        set { stateLock.lock(); _seekTime = newValue; stateLock.unlock() }
    }
    fileprivate let options: KSOptions
    fileprivate var decoderMap = [Int32: DecodeProtocol]()
    private var lastPacketMap = [Int32: Packet]()
    private let stateLock = NSLock()
    private var decodeGeneration: UInt64 = 0
    private var admittedTrackID: Int32?
    private var decodingPaused = false
    private var releaseDecoderOnFlush = false
    private let videoDecodeMetrics = OSAllocatedUnfairLock(initialState: VideoDecodeMetrics())
    private var lastPublishedVideoDecodeMetrics = VideoDecodeMetrics()
    private let activeDecoderLock = NSLock()
    private var activeDecoder: DecodeProtocol?

    fileprivate var isDecodingPaused: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return decodingPaused
    }

    fileprivate func admits(_ packet: Packet) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return !decodingPaused && packet.decodeGeneration == decodeGeneration &&
            (admittedTrackID == nil || packet.assetTrack?.trackID == admittedTrackID) &&
            codecState != .closed && codecState != .failed
    }

    func setDecodingPaused(_ paused: Bool) {
        stateLock.lock()
        guard codecState != .closed, codecState != .failed else {
            stateLock.unlock()
            return
        }
        decodingPaused = paused
        if paused {
            releaseDecoderOnFlush = true
            codecState = .flush
            isEndOfFile = false
            isLoopModel = false
        }
        stateLock.unlock()
        if paused { outputRenderQueue.flush() }
    }

    func markDecoderForReleaseOnFlush() {
        stateLock.lock()
        if codecState != .closed && codecState != .failed { releaseDecoderOnFlush = true }
        stateLock.unlock()
    }

    fileprivate func flushDecoder() {
        stateLock.lock()
        let release = releaseDecoderOnFlush
        releaseDecoderOnFlush = false
        stateLock.unlock()
        if release {
            let hadDecoders = !decoderMap.isEmpty
            decoderMap.values.forEach { $0.shutdown() }
            decoderMap.removeAll()
            lastPacketMap.removeAll()
            appliedGeneration = 0
            if hadDecoders { refreshVideoDecodeMetrics() }
        } else {
            decoderMap.values.forEach { $0.doFlushCodec() }
        }
        stateLock.lock()
        if codecState == .flush, !releaseDecoderOnFlush { codecState = .decoding }
        stateLock.unlock()
    }
    var generation: UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return decodeGeneration
    }
    private var codecState = MECodecState.idle
    fileprivate var state: MECodecState {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return codecState
        }
        set {
            stateLock.lock()
            if codecState != .closed, codecState != .failed || newValue == .closed {
                codecState = newValue
            }
            stateLock.unlock()
            if newValue == .finished {
                seekTime = 0
            }
        }
    }

    var isEndOfFile: Bool = false {
        didSet { if isEndOfFile { endOfInput() } }
    }
    var packetCount: Int { 0 }
    var isHardwareDecoding: Bool { videoDecodeMetrics.withLock { $0.isHardwareDecoding } }
    var hwDecodeFallback: Bool { videoDecodeMetrics.withLock { $0.hwDecodeFallback } }
    var videoPixelFormat: String { videoDecodeMetrics.withLock { $0.videoPixelFormat } }

    private func refreshVideoDecodeMetrics() {
        guard mediaType == .video else { return }
        var isHardwareDecoding = false
        var hwDecodeFallback = false
        var videoPixelFormat = ""
        for decoder in decoderMap.values {
            if decoder.isHardwareDecoding { isHardwareDecoding = true }
            if decoder.hwDecodeFallback { hwDecodeFallback = true }
            if videoPixelFormat.isEmpty, !decoder.videoPixelFormat.isEmpty {
                videoPixelFormat = decoder.videoPixelFormat
            }
        }
        let metrics = VideoDecodeMetrics(
            isHardwareDecoding: isHardwareDecoding,
            hwDecodeFallback: hwDecodeFallback,
            videoPixelFormat: videoPixelFormat
        )
        guard metrics != lastPublishedVideoDecodeMetrics else { return }
        lastPublishedVideoDecodeMetrics = metrics
        videoDecodeMetrics.withLock { $0 = metrics }
    }
    var packetBytes: Int64 { 0 }
    let description: String
    weak var delegate: CodecCapacityDelegate?
    let mediaType: AVFoundation.AVMediaType
    let outputRenderQueue: CircularBuffer<Frame>
    var isLoopModel = false
    var frameCount: Int { outputRenderQueue.count }
    var frameMaxCount: Int {
        outputRenderQueue.maxCount
    }

    var fps: Float {
        outputRenderQueue.fps
    }

    var bufferedEndTime: TimeInterval? {
        outputRenderQueue.peekLast()?.seconds
    }

    required init(mediaType: AVFoundation.AVMediaType, frameCapacity: UInt8, options: KSOptions) {
        self.options = options
        self.mediaType = mediaType
        description = mediaType.rawValue
        // 默认缓存队列大小跟帧率挂钩,经测试除以4，最优
        if mediaType == .audio {
            outputRenderQueue = CircularBuffer(initialCapacity: Int(frameCapacity), expanding: false)
        } else if mediaType == .video {
            outputRenderQueue = CircularBuffer(initialCapacity: Int(frameCapacity), sorted: true, expanding: false)
        } else {
            // 有的图片字幕不按顺序来输出，所以要排序下。
            outputRenderQueue = CircularBuffer(initialCapacity: Int(frameCapacity), sorted: true)
        }
    }

    func decode() {
        guard state != .closed else { return }
        isEndOfFile = false
        state = .decoding
    }

    func seek(time: TimeInterval, generation: UInt64) {
        stateLock.lock()
        guard codecState != .closed, codecState != .failed, generation >= decodeGeneration else {
            stateLock.unlock()
            return
        }
        decodeGeneration = generation
        admittedTrackID = nil
        codecState = .flush
        _seekTime = options.isAccurateSeek ? time : 0
        isEndOfFile = false
        stateLock.unlock()
        outputRenderQueue.flush()
        isLoopModel = false
    }

    func prepareForTrackSwitch(generation: UInt64, targetTrackID: Int32) {
        stateLock.lock()
        decodeGeneration = generation
        admittedTrackID = targetTrackID
        codecState = .flush
        _seekTime = 0
        isEndOfFile = false
        isLoopModel = false
        stateLock.unlock()
        outputRenderQueue.flush()
    }

    func updateSeekTimeForTrackSwitch(_ targetTime: TimeInterval, expectedGeneration: UInt64) {
        stateLock.lock()
        if decodeGeneration == expectedGeneration && codecState != .closed && codecState != .failed {
            _seekTime = targetTime
            isEndOfFile = false
            isLoopModel = false
        }
        stateLock.unlock()
    }

    func releaseInactiveDecoders(keepingTrackID: Int32) {
        guard decoderMap.count > 1 || (decoderMap.count == 1 && decoderMap[keepingTrackID] == nil) else { return }
        var removed = false
        for trackID in decoderMap.keys where trackID != keepingTrackID {
            decoderMap.removeValue(forKey: trackID)?.shutdown()
            lastPacketMap.removeValue(forKey: trackID)
            removed = true
        }
        if removed { refreshVideoDecodeMetrics() }
    }

    func canSeekInBuffer(to targetSeconds: TimeInterval) -> Bool {
        guard state != .closed, state != .failed, targetSeconds.isFinite else { return false }
        return outputRenderQueueCovers(targetSeconds)
    }

    func seekInBuffer(to targetSeconds: TimeInterval) -> Bool {
        guard state != .closed, state != .failed, targetSeconds.isFinite else { return false }
        guard outputRenderQueueCovers(targetSeconds) else { return false }
        outputRenderQueue.dropPrefix { $0.seconds < targetSeconds - 0.05 }
        return true
    }

    func outputRenderQueueCovers(_ targetSeconds: TimeInterval) -> Bool {
        guard let lastFrame = outputRenderQueue.peekLast(), lastFrame.seconds >= targetSeconds else { return false }
        return outputRenderQueue.contains { $0.seconds <= targetSeconds + 0.15 }
    }

    /// Drops the buffered prefix atomically with the codec state switch so an
    /// in-flight decode step cannot consume the anchored keyframe.
    fileprivate func applyBufferedSeek(to targetSeconds: TimeInterval, dropPrefix: () -> Bool) -> Bool {
        stateLock.lock()
        guard codecState != .closed, codecState != .failed, dropPrefix() else {
            stateLock.unlock()
            return false
        }
        _seekTime = targetSeconds
        codecState = .flush
        stateLock.unlock()
        outputRenderQueue.flush()
        return true
    }

    func putPacket(packet: Packet) {
        guard admits(packet) else { return }
        if state == .flush { flushDecoder() }
        if state == .decoding {
            doDecode(packet: packet)
        }
    }

    func getOutputRender(where predicate: ((Frame, Int) -> Bool)?) -> Frame? {
        while let frame = outputRenderQueue.pop(where: { [self] frame, count in
            frame.decodeGeneration != generation || (predicate?(frame, count) ?? true)
        }) {
            if frame.decodeGeneration == generation { return frame }
        }
        if state == .finished, frameCount == 0 {
            delegate?.codecDidFinished(track: self)
        }
        return nil
    }

    func shutdown() {
        state = .closed
        activeDecoderLock.lock()
        activeDecoder?.wake()
        activeDecoderLock.unlock()
        outputRenderQueue.shutdown()
    }

    func shutdownAndWait() {
        shutdown()
        decoderMap.values.forEach { $0.shutdown() }
        decoderMap.removeAll()
        lastPacketMap.removeAll()
    }

    func endOfInput() {
        finishDecoding()
    }

    /// Drain delayed frames on the decoder executor before publishing EOF.
    fileprivate func finishDecoding() {
        let generation = self.generation
        for (id, decoder) in decoderMap {
            guard let packet = lastPacketMap[id], packet.decodeGeneration == generation else { continue }
            decoder.finish(from: packet) { [weak self] result in
                self?.receive(result, from: packet, decoder: decoder)
            }
        }
        if generation == self.generation, state == .decoding { state = .finished }
    }

    private var lastPacketBytes = Int32(0)
    private var lastPacketSeconds = Double(-1)
    private var appliedGeneration: UInt64 = 0
    var bitrate = Double(0)
    fileprivate func doDecode(packet: Packet) {
        guard admits(packet), state == .decoding else { return }
        if appliedGeneration != packet.decodeGeneration {
            decoderMap.values.forEach { $0.doFlushCodec() }
            lastPacketMap.removeAll()
            appliedGeneration = packet.decodeGeneration
        }
        if packet.isKeyFrame, packet.assetTrack.mediaType != .subtitle {
            let seconds = packet.seconds
            let diff = seconds - lastPacketSeconds
            if lastPacketSeconds < 0 || diff < 0 {
                bitrate = 0
                lastPacketBytes = 0
                lastPacketSeconds = seconds
            } else if diff > 1 {
                bitrate = Double(lastPacketBytes) / diff
                lastPacketBytes = 0
                lastPacketSeconds = seconds
            }
        }
        lastPacketBytes += packet.size
        releaseInactiveDecoders(keepingTrackID: packet.assetTrack.trackID)
        let decoder: DecodeProtocol
        do {
            if let existing = decoderMap[packet.assetTrack.trackID] {
                decoder = existing
            } else {
                decoder = try makeDecode(assetTrack: packet.assetTrack)
                decoderMap[packet.assetTrack.trackID] = decoder
                refreshVideoDecodeMetrics()
            }
        } catch {
            state = .failed
            delegate?.codecDidFail(error: error)
            return
        }
//        var startTime = CACurrentMediaTime()
        lastPacketMap[packet.assetTrack.trackID] = packet
        activeDecoderLock.lock()
        activeDecoder = decoder
        activeDecoderLock.unlock()
        decoder.decodeFrame(from: packet) { [weak self] result in
            self?.receive(result, from: packet, decoder: decoder)
        }
        activeDecoderLock.lock()
        activeDecoder = nil
        activeDecoderLock.unlock()
        if options.decodeAudioTime == 0, mediaType == .audio {
            options.decodeAudioTime = CACurrentMediaTime()
        }
        if options.decodeVideoTime == 0, mediaType == .video {
            options.decodeVideoTime = CACurrentMediaTime()
        }
    }

    private func receive(_ result: Result<MEFrame, Error>, from packet: Packet, decoder: DecodeProtocol) {
        guard admits(packet), state == .decoding else { return }
        do {
//                if packet.assetTrack.mediaType == .video {
//                    print("[video] decode time: \(CACurrentMediaTime()-startTime)")
//                    startTime = CACurrentMediaTime()
//                }
            var frame = try result.get()
            if self.state == .flush || self.state == .closed {
                return
            }
            if frame.duration == 0, frame is VideoVTBFrame,
               packet.assetTrack.nominalFrameRate > 0, frame.timebase.num > 0 {
                frame.duration = max(1, Int64((Double(frame.timebase.den) /
                    (Double(frame.timebase.num) * Double(packet.assetTrack.nominalFrameRate))).rounded()))
            }
            stateLock.lock()
            let seekTime = _seekTime
            var clearSeekTime = false
            if seekTime > 0 {
                let timestamp = frame.timestamp + frame.duration
                if timestamp <= 0 || frame.timebase.cmtime(for: timestamp).seconds <= seekTime {
                    stateLock.unlock()
                    return
                }
                if frame is VideoVTBFrame, frame.seconds < seekTime {
                    frame.timestamp = Int64((seekTime * Double(frame.timebase.den) / Double(frame.timebase.num)).rounded())
                    frame.duration = max(0, timestamp - frame.timestamp)
                }
                clearSeekTime = true
            }
            if clearSeekTime { _seekTime = 0 }
            stateLock.unlock()
            if let frame = frame as? Frame {
                frame.decodeGeneration = packet.decodeGeneration
                self.outputRenderQueue.push(frame)
                self.outputRenderQueue.fps = packet.assetTrack.nominalFrameRate
            }
            if mediaType == .video,
               decoder.isHardwareDecoding != lastPublishedVideoDecodeMetrics.isHardwareDecoding
                || decoder.hwDecodeFallback != lastPublishedVideoDecodeMetrics.hwDecodeFallback
                || decoder.videoPixelFormat != lastPublishedVideoDecodeMetrics.videoPixelFormat
            {
                refreshVideoDecodeMetrics()
            }
        } catch {
            KSLog("Decoder did Failed : \(error)")
            if decoder is VideoToolboxDecode, !packet.assetTrack.requiresDolbyVision {
                decoder.shutdown()
                self.decoderMap[packet.assetTrack.trackID] = FFmpegDecode(assetTrack: packet.assetTrack, options: self.options)
                refreshVideoDecodeMetrics()
                KSLog("VideoCodec switch to software decompression")
                self.doDecode(packet: packet)
            } else {
                refreshVideoDecodeMetrics()
                self.state = .failed
                self.delegate?.codecDidFail(error: error)
            }
        }
    }
}

final class AsyncPlayerItemTrack<Frame: MEFrame>: SyncPlayerItemTrack<Frame> {
    private let operationQueue = OperationQueue()
    private var decodeOperation: BlockOperation?
    // 无缝播放使用的PacketQueue
    private var loopPacketQueue: CircularBuffer<Packet>?
    var packetQueue = CircularBuffer<Packet>()
    override var packetBytes: Int64 { packetQueue.totalBytes + (loopPacketQueue?.totalBytes ?? 0) }
    override var packetCount: Int { packetQueue.count }
    override var bufferedEndTime: TimeInterval? {
        let frameEnd = outputRenderQueue.peekLast()?.seconds
        let packetEnd = packetQueue.peekLast()?.seconds
        return [frameEnd, packetEnd]
            .compactMap { value -> TimeInterval? in
                guard let value, value.isFinite, value >= 0 else { return nil }
                return value
            }
            .max()
    }

    override func endOfInput() {
        packetQueue.wake()
    }
    override var isLoopModel: Bool {
        didSet {
            if isLoopModel {
                loopPacketQueue = CircularBuffer<Packet>()
                isEndOfFile = true
            } else {
                if let loopPacketQueue {
                    packetQueue.shutdown()
                    packetQueue = loopPacketQueue
                    self.loopPacketQueue = nil
                    isEndOfFile = false
                    state = .flush
                    if decodeOperation?.isFinished == true {
                        decode()
                    }
                }
            }
        }
    }

    required init(mediaType: AVFoundation.AVMediaType, frameCapacity: UInt8, options: KSOptions) {
        super.init(mediaType: mediaType, frameCapacity: frameCapacity, options: options)
        operationQueue.name = "KSPlayer_" + mediaType.rawValue
        operationQueue.maxConcurrentOperationCount = 1
        operationQueue.qualityOfService = .userInteractive
    }

    override func putPacket(packet: Packet) {
        guard admits(packet) else { return }
        if isLoopModel {
            loopPacketQueue?.push(packet)
        } else {
            packetQueue.push(packet)
        }
    }

    func prepareAudioSwitchVideoSplice(minTime: TimeInterval, currentTime: TimeInterval) -> (timestamp: Int64, seconds: TimeInterval)? where Frame == VideoVTBFrame {
        let first = packetQueue.truncateTail(fromFirstWhere: { $0.isKeyFrame && $0.timestamp != Int64.min && $0.seconds >= minTime })
        let packet = first ?? packetQueue.truncateTail(fromLastWhere: { $0.isKeyFrame && $0.timestamp != Int64.min && $0.seconds > currentTime })
        guard let packet else { return nil }
        return (packet.timestamp, packet.seconds)
    }

    func prepareForAudioTrackSwitch() {
        packetQueue.flush()
        loopPacketQueue = nil
        packetQueue.wake()
        if decodeOperation?.isFinished == true { decode() }
    }

    override func setDecodingPaused(_ paused: Bool) {
        super.setDecodingPaused(paused)
        if paused {
            packetQueue.flush()
            loopPacketQueue = nil
        }
        packetQueue.wake()
        if !paused, decodeOperation?.isFinished == true { decode() }
    }

    override func decode() {
        guard state != .closed else { return }
        isEndOfFile = false
        guard operationQueue.operationCount == 0 else { return }
        let decodeOperation = BlockOperation { [weak self] in
            guard let self else { return }
            Thread.current.name = self.operationQueue.name
            Thread.current.stackSize = KSOptions.stackSize
            self.decodeThread()
        }
        decodeOperation.queuePriority = .veryHigh
        decodeOperation.qualityOfService = .userInteractive
        self.decodeOperation = decodeOperation
        operationQueue.addOperation(decodeOperation)
    }

    private func decodeThread() {
        defer {
            decoderMap.values.forEach { $0.shutdown() }
            decoderMap.removeAll()
        }
        guard state != .closed else { return }
        if state == .idle { state = .decoding }
        decoderMap.values.forEach { $0.decode() }
        outerLoop: while decodeOperation?.isCancelled == false {
            switch state {
            case .idle:
                break outerLoop
            case .closed, .failed:
                break outerLoop
            case .finished:
                // Keep the executor available for a seek after EOF. Flush,
                // loop swap or shutdown wakes it; no frame/packet is consumed.
                _ = packetQueue.pop(wait: true, where: { _, _ in false })
            case .flush:
                flushDecoder()
            case .decoding:
                if isDecodingPaused {
                    _ = packetQueue.pop(wait: true)
                    continue
                }
                if isEndOfFile, packetQueue.count == 0 {
                    finishDecoding()
                } else {
                    guard let packet = packetQueue.pop(wait: true), state != .flush, state != .closed else {
                        continue
                    }
                    autoreleasepool {
                        doDecode(packet: packet)
                    }
                }
            }
        }
    }

    override func seek(time: TimeInterval, generation: UInt64) {
        super.seek(time: time, generation: generation)
        packetQueue.flush()
        loopPacketQueue = nil
        if decodeOperation?.isFinished == true { decode() }
    }

    override func canSeekInBuffer(to targetSeconds: TimeInterval) -> Bool {
        guard state != .closed, state != .failed, targetSeconds.isFinite else { return false }
        if outputRenderQueueCovers(targetSeconds) { return true }
        guard let lastPacket = packetQueue.peekLast(), lastPacket.seconds >= targetSeconds else { return false }
        if mediaType == .video {
            return packetQueue.contains { $0.isKeyFrame && $0.seconds <= targetSeconds }
        }
        if mediaType == .audio || mediaType == .subtitle {
            return packetQueue.contains { $0.seconds <= targetSeconds }
        }
        return false
    }

    override func seekInBuffer(to targetSeconds: TimeInterval) -> Bool {
        guard state != .closed, state != .failed, targetSeconds.isFinite else { return false }
        if outputRenderQueueCovers(targetSeconds) {
            outputRenderQueue.dropPrefix { $0.seconds < targetSeconds - 0.05 }
            return true
        }
        guard let lastPacket = packetQueue.peekLast(), lastPacket.seconds >= targetSeconds else { return false }
        let anchor: (Packet) -> Bool
        if mediaType == .video {
            anchor = { $0.isKeyFrame && $0.seconds <= targetSeconds }
        } else if mediaType == .audio || mediaType == .subtitle {
            anchor = { $0.seconds <= targetSeconds }
        } else {
            return false
        }
        let applied = applyBufferedSeek(to: targetSeconds) {
            packetQueue.dropPrefixKeepingFromLast(where: anchor)
        }
        if applied {
            packetQueue.wake()
        }
        return applied
    }

    override func shutdown() {
        super.shutdown()
        packetQueue.shutdown()
        loopPacketQueue?.shutdown()
    }

    override func shutdownAndWait() {
        shutdown()
        operationQueue.waitUntilAllOperationsAreFinished()
        super.shutdownAndWait()
    }
}

public extension Dictionary {
    mutating func value(for key: Key, default defaultValue: @autoclosure () -> Value) -> Value {
        if let value = self[key] {
            return value
        } else {
            let value = defaultValue()
            self[key] = value
            return value
        }
    }
}

protocol DecodeProtocol {
    func wake()
    var isHardwareDecoding: Bool { get }
    var hwDecodeFallback: Bool { get }
    var videoPixelFormat: String { get }
    func decode()
    func decodeFrame(from packet: Packet, completionHandler: @escaping (Result<MEFrame, Error>) -> Void)
    func finish(from packet: Packet, completionHandler: @escaping (Result<MEFrame, Error>) -> Void)
    func doFlushCodec()
    func shutdown()
}

extension DecodeProtocol {
    func wake() {}
    var isHardwareDecoding: Bool { false }
    var hwDecodeFallback: Bool { false }
    var videoPixelFormat: String { "" }
    func finish(from packet: Packet, completionHandler: @escaping (Result<MEFrame, Error>) -> Void) {}
}

extension SyncPlayerItemTrack {
    func makeDecode(assetTrack: FFmpegAssetTrack) throws -> DecodeProtocol {
        try autoreleasepool {
            if mediaType == .subtitle {
                return SubtitleDecode(assetTrack: assetTrack, options: options)
            } else {
                if assetTrack.requiresDolbyVision {
                    if let error = assetTrack.dolbyVisionError { throw error }
                    guard options.isUseDisplayLayer(),
                          let session = DecompressionSession(assetTrack: assetTrack, options: options)
                    else {
                        throw NSError(errorCode: .unsupportedDolbyVision)
                    }
                    return VideoToolboxDecode(options: options, session: session)
                }
                if mediaType == .video, options.asynchronousDecompression, options.hardwareDecode,
                   let session = DecompressionSession(assetTrack: assetTrack, options: options)
                {
                    return VideoToolboxDecode(options: options, session: session)
                } else {
                    return FFmpegDecode(assetTrack: assetTrack, options: options)
                }
            }
        }
    }
}
