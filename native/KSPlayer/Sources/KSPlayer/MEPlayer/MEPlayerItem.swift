//
//  MEPlayerItem.swift
//  KSPlayer
//
//  Created by kintan on 2018/3/9.
//

import AVFoundation
import FFmpegKit
import Libavcodec
import Libavfilter
import Libavformat
import os

private let immediateInterrupt: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { _ in 1 }

public final class MEPlayerItem: @unchecked Sendable {
    private let url: URL
    private let options: KSOptions
    private let operationQueue = OperationQueue()
    private let condition = NSCondition()
    private let lifecycleLock = NSRecursiveLock()
    private var shutdownRequested = false
    private var shutdownFinished = false
    private var shutdownCompletions = [() -> Void]()
    private var formatCtx: UnsafeMutablePointer<AVFormatContext>?
    private var outputFormatCtx: UnsafeMutablePointer<AVFormatContext>?
    private var outputPacket: UnsafeMutablePointer<AVPacket>?
    private var streamMapping = [Int: Int]()
    private var openOperation: BlockOperation?
    private var readOperation: BlockOperation?
    private var readLoopRunning = false
    private var closeOperation: BlockOperation?
    private final class SeekRequest {
        let time: TimeInterval
        let completion: (Bool) -> Void
        var cancelled = false
        init(time: TimeInterval, completion: @escaping (Bool) -> Void) {
            self.time = time
            self.completion = completion
        }
    }

    private var pendingSeek: SeekRequest?
    private var activeSeek: SeekRequest?
    private var interruptRequested = false
    private var pendingDeferredReadError: NSError?
    private var runtimeMaxBufferDuration: TimeInterval
    private var runtimeMaxBufferBytes: Int64
    private var inputGeneration: UInt64 = 0
    private var audioInputGeneration: UInt64 = 0
    enum TrackSelectionResult { case ignored, audioSeamless, fullSeek(videoChanged: Bool) }
    var onAudioSwitchFallbackSeek: (() -> Void)?
    private struct AudioTrackSwitchRequest { let targetTrackID: Int32; let audioGeneration: UInt64 }
    private var pendingAudioSwitch: AudioTrackSwitchRequest?
    private var activeVideoSpliceTimestamp: Int64?
    private var hasPendingAudioSwitch: Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return pendingAudioSwitch != nil
    }
    private struct ClockState {
        var audioClock = KSClock()
        var videoClock = KSClock(continuous: true)
        var isAudioStalled = true
        var audioUnderrunFrozen = false
        var acceptsAudio = false
        var clockGeneration: UInt64 = 0
        var audioUnderruns: UInt64 = 0
    }
    private let clockLock = OSAllocatedUnfairLock(initialState: ClockState())
    private struct AudioReadState {
        var isReadable = false
        var track: SyncPlayerItemTrack<AudioFrame>?
    }
    private let audioReadLock = OSAllocatedUnfairLock(initialState: AudioReadState())
    private let capacityNotifyLock = OSAllocatedUnfairLock(initialState: false)
    private let capacityQueue = DispatchQueue(label: "ks.player.capacity", qos: .utility)
    private struct CapacityDeliverySnapshot {
        let isPlayable: Bool
        let isFirst: Bool
        let isSeek: Bool
        let isEndOfFile: Bool
        let normalizedProgress: Int
        let bufferedEndTime: TimeInterval
    }
    private var lastDeliveredCapacity: CapacityDeliverySnapshot?
    private var capacityClosed = false
    private func withClockState<T>(_ body: (inout ClockState) -> T) -> T { clockLock.withLock(body) }
    private func clockSnapshot() -> ClockState { clockLock.withLock { $0 } }
    private var isFirst = true
    private var isSeek = false
    private var allPlayerItemTracks = [PlayerItemTrackProtocol]()
    private var maxFrameDuration = 10.0
    private var videoAudioTracks = [PlayerItemTrackProtocol]()
    private var videoDecodingPaused: Bool
    private var tracksDiscardDirty = true

    private var isVideoDecodingPaused: Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return videoDecodingPaused
    }

    private var activeCapacityTracks: [PlayerItemTrackProtocol] {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        if videoDecodingPaused, let audioTrack { return [audioTrack] }
        return videoAudioTracks
    }

    var hasAudioTrack: Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return audioTrack != nil
    }

    var hasPlayableAudioFrame: Bool {
        lifecycleLock.lock()
        let track = audioTrack
        lifecycleLock.unlock()
        return (track?.frameCount ?? 0) > 0
    }

    var isAudioTrackExhausted: Bool {
        lifecycleLock.lock()
        let track = audioTrack
        lifecycleLock.unlock()
        guard let track else { return true }
        return track.isEndOfFile && track.frameCount == 0 && track.packetCount == 0
    }

    func setVideoDecodingPaused(_ paused: Bool) {
        lifecycleLock.lock()
        let changed = videoDecodingPaused != paused
        videoDecodingPaused = paused
        let track = videoTrack
        lifecycleLock.unlock()
        track?.setDecodingPaused(paused)
        if changed { updateCapacityTimerState() }
        wakeReadThread()
    }

    func resumeReadingAfterFailedForegroundResync() {
        setVideoDecodingPaused(false)
        lifecycleLock.lock()
        if sourceState == .seekCancelled, pendingSeek == nil, activeSeek == nil { state = .reading }
        lifecycleLock.unlock()
        wakeReadThread()
    }
    private var videoTrack: SyncPlayerItemTrack<VideoVTBFrame>?
    private var audioTrack: SyncPlayerItemTrack<AudioFrame>?
    private(set) var assetTracks = [FFmpegAssetTrack]()
    private var videoAdaptation: VideoAdaptationState?
    private var videoDisplayCount = UInt8(0)
    private var hasDisplayedFirstFrame = false
    private var seekByBytes = false
    private var lastVideoDisplayTime = CACurrentMediaTime()
    public private(set) var chapters: [Chapter] = []
    public var currentPlaybackTime: TimeInterval {
        let clock = mainClock()
        let current = clock.getTime()
        return current.isFinite ? max(0, current - startTime.seconds) : max(0, (clock.time - startTime).seconds)
    }

    /// Truthful upper bound of the media time already buffered in memory across
    /// the active video/audio tracks, clamped to `[currentPlaybackTime, duration]`.
    public var bufferedPacketBytes: Int64 {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return activeCapacityTracks.reduce(Int64(0)) { $0 + $1.packetBytes }
    }

    public func updateBufferLimits(maxDuration: TimeInterval, maxBytes: Int64) {
        lifecycleLock.lock()
        runtimeMaxBufferDuration = maxDuration
        runtimeMaxBufferBytes = maxBytes
        let computed = options.playable(capacitys: activeCapacityTracks.map { $0 as CapacityProtocol },
                                        isFirst: isFirst, isSeek: isSeek)
        let loadedTime = max(0, bufferedEndTime - currentPlaybackTime)
        let progress = options.preferredForwardBufferDuration == 0
            ? 100 : loadedTime * 100.0 / options.preferredForwardBufferDuration
        let loadingState = LoadingState(loadedTime: loadedTime, progress: progress,
                                        packetCount: computed.packetCount, frameCount: computed.frameCount,
                                        isEndOfFile: computed.isEndOfFile, isPlayable: computed.isPlayable,
                                        isFirst: computed.isFirst, isSeek: computed.isSeek)
        let shouldPause = shouldPauseReading()
        let shouldResume = shouldResumeReading(loadingState: loadingState)
        lifecycleLock.unlock()
        if shouldPause { pause() } else if shouldResume { resume() }
    }

    private func shouldPauseReading() -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        let byteLimit = runtimeMaxBufferBytes > 0 && bufferedPacketBytes >= runtimeMaxBufferBytes
        let tracks = activeCapacityTracks
        let durationLimit = runtimeMaxBufferDuration > 0 && !tracks.isEmpty && tracks.allSatisfy { $0.loadedTime > runtimeMaxBufferDuration }
        return byteLimit || durationLimit
    }

    private func shouldResumeReading(loadingState: LoadingState) -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard loadingState.isPlayable else { return true }
        let bytesAllowed = runtimeMaxBufferBytes <= 0 || bufferedPacketBytes < (runtimeMaxBufferBytes * 3) / 4
        let durationAllowed = runtimeMaxBufferDuration <= 0 || loadingState.loadedTime < runtimeMaxBufferDuration / 2
        return bytesAllowed && durationAllowed
    }

    public var bufferedEndTime: TimeInterval {
        let playbackTime = currentPlaybackTime
        lifecycleLock.lock()
        let deferredErrorPending = pendingDeferredReadError != nil
        lifecycleLock.unlock()
        let tracks = activeCapacityTracks
        guard !tracks.isEmpty else { return playbackTime }
        let minimum = tracks
            .map { track in
                if track.isEndOfFile && duration > 0 && !deferredErrorPending {
                    return duration
                }
                return (track.bufferedEndTime ?? (playbackTime + startTime.seconds)) - startTime.seconds
            }
            .min() ?? playbackTime
        let clamped = max(playbackTime, minimum)
        return duration > 0 ? min(duration, clamped) : clamped
    }

    /// 最近一帧绘制到 display layer 的 PTS——即画面上正在显示的那一帧。每次
    /// `setVideo(time:position:)` 渲染时更新；暂停 / stall 时无新帧绘制即冻结在最后一帧。
    /// 与 `currentPlaybackTime` 的差别：后者跟 audioClock，而 audioClock 在 prefill /
    /// cold-start / seek 后会瞬间被推到音频 buffer 头，跑在画面之前。
    public var displayedVideoTime: TimeInterval {
        (clockSnapshot().videoClock.time - startTime).seconds
    }

    private var startTime = CMTime.zero
    public private(set) var duration: TimeInterval = 0
    public private(set) var fileSize: Double = 0
    public private(set) var naturalSize = CGSize.zero
    public private(set) var videoRotationDegrees: Int = 0
    private var error: NSError? {
        didSet {
            if error != nil {
                state = .failed
            }
        }
    }

    private var isPlaybackActive = false
    private var needsPlayableDelivery = true
    private var isCapacityTimerRunning = false
    private var capacityTimer: DispatchSourceTimer?
    private var capacityTimerInterval: TimeInterval = 0
    private var sourceState = MESourceState.idle

    private func updateSourceStateLocked(_ next: MESourceState) {
        sourceState = next
        let readable = next == .reading || next == .paused || next == .finished
        audioReadLock.withLock { $0.isReadable = readable }
    }

    private func setAudioTrack(_ track: SyncPlayerItemTrack<AudioFrame>?) {
        audioTrack = track
        audioReadLock.withLock { $0.track = track }
    }

    private var state: MESourceState {
        get {
            lifecycleLock.lock()
            defer { lifecycleLock.unlock() }
            return sourceState
        }
        set {
            lifecycleLock.lock()
            if (shutdownRequested && newValue != .closed) || (sourceState == .failed && newValue != .closed) {
                lifecycleLock.unlock()
                return
            }
            updateSourceStateLocked(newValue)
            let shouldNotifyCapacity = (newValue == .paused || newValue == .finished)
                && (needsPlayableDelivery || isFirst || isSeek)
            lifecycleLock.unlock()
            switch newValue {
            case .opened:
                delegate?.sourceDidOpened()
            case .closed:
                capacityQueue.async { [weak self] in
                    self?.stopCapacityTimerOnCapacityQueue(invalidate: true)
                }
            case .failed:
                delegate?.sourceDidFailed(error: error)
                capacityQueue.async { [weak self] in
                    self?.stopCapacityTimerOnCapacityQueue(invalidate: false)
                }
            case .idle, .opening, .reading, .seeking, .seekCancelled, .paused, .finished:
                updateCapacityTimerState()
                if shouldNotifyCapacity {
                    scheduleCapacityChange()
                }
            }
        }
    }

    private func stopCapacityTimerOnCapacityQueue(invalidate: Bool) {
        isCapacityTimerRunning = false
        if invalidate {
            capacityTimer?.cancel()
            capacityTimer = nil
            capacityTimerInterval = 0
        } else {
            capacityTimer?.schedule(deadline: .distantFuture)
        }
    }

    private func updateCapacityTimerState() {
        capacityQueue.async { [weak self] in
            self?.updateCapacityTimerStateOnCapacityQueue()
        }
    }

    private func updateCapacityTimerStateOnCapacityQueue() {
        guard !capacityClosed else {
            stopCapacityTimerOnCapacityQueue(invalidate: true)
            return
        }
        lifecycleLock.lock()
        let currentState = sourceState
        let active = isPlaybackActive
        let pendingPlayable = needsPlayableDelivery || isFirst || isSeek
        let isShutdown = shutdownRequested
        let audioOnlyBackground = videoDecodingPaused
        lifecycleLock.unlock()
        guard !isShutdown, currentState != .closed else {
            stopCapacityTimerOnCapacityQueue(invalidate: true)
            return
        }
        let shouldRun = currentState == .reading
            || ((active || pendingPlayable) && (currentState == .paused || currentState == .finished))
        guard shouldRun else {
            if isCapacityTimerRunning {
                stopCapacityTimerOnCapacityQueue(invalidate: false)
            }
            return
        }
        let desiredInterval: TimeInterval
        let desiredLeeway: DispatchTimeInterval
        if pendingPlayable {
            desiredInterval = 0.15
            desiredLeeway = .milliseconds(50)
        } else if audioOnlyBackground {
            desiredInterval = 1.0
            desiredLeeway = .milliseconds(250)
        } else {
            desiredInterval = 0.5
            desiredLeeway = .milliseconds(100)
        }
        if capacityTimer == nil || capacityTimerInterval != desiredInterval {
            let wasRunning = isCapacityTimerRunning
            capacityTimer?.cancel()
            capacityTimer = nil
            let timer = DispatchSource.makeTimerSource(queue: capacityQueue)
            let deadline: DispatchTime = (!wasRunning || pendingPlayable) ? .now() : (.now() + desiredInterval)
            timer.schedule(deadline: deadline, repeating: desiredInterval, leeway: desiredLeeway)
            timer.setEventHandler { [weak self] in
                self?.evaluateCapacityOnCapacityQueue()
            }
            capacityTimer = timer
            capacityTimerInterval = desiredInterval
            isCapacityTimerRunning = true
            timer.resume()
        } else if !isCapacityTimerRunning {
            capacityTimer?.schedule(deadline: .now(), repeating: desiredInterval, leeway: desiredLeeway)
            isCapacityTimerRunning = true
        }
    }

    deinit {
        capacityTimer?.cancel()
    }

    lazy var dynamicInfo = DynamicInfo { [weak self] in
        // metadata可能会实时变化。所以把它放在DynamicInfo里面
        toDictionary(self?.formatCtx?.pointee.metadata)
    } bytesRead: { [weak self] in
        self?.formatCtx?.pointee.pb?.pointee.bytes_read ?? 0
    } audioBitrate: { [weak self] in
        Int(8 * (self?.audioTrack?.bitrate ?? 0))
    } videoBitrate: { [weak self] in
        Int(8 * (self?.videoTrack?.bitrate ?? 0))
    } isHardwareDecoding: { [weak self] in
        self?.videoTrack?.isHardwareDecoding ?? false
    } hwDecodeFallback: { [weak self] in
        self?.videoTrack?.hwDecodeFallback ?? false
    } videoPixelFormat: { [weak self] in
        self?.videoTrack?.videoPixelFormat ?? ""
    } videoQueuePackets: { [weak self] in
        self?.videoTrack?.packetCount ?? 0
    } audioQueuePackets: { [weak self] in
        self?.audioTrack?.packetCount ?? 0
    } videoFrameQueue: { [weak self] in
        self?.videoTrack?.frameCount ?? 0
    } audioUnderruns: { [weak self] in
        self?.clockSnapshot().audioUnderruns ?? 0
    }

    private static var onceInitial: Void = {
        _ = avformat_network_init()
        av_log_set_callback { ptr, _, format, args in
            // Only the idet filter's numeric statistics are consumed. Never
            // format or forward arbitrary network/demuxer diagnostic text.
            guard let ptr, let format,
                  String(cString: format).hasPrefix("Repeated Field:"),
                  ptr.assumingMemoryBound(to: UnsafePointer<AVClass>.self).pointee == avfilter_get_class(),
                  let opaque = ptr.assumingMemoryBound(to: AVFilterContext.self).pointee.graph?.pointee.opaque,
                  let args else { return }
            let log = NSString(format: String(cString: format), arguments: args) as String
            Unmanaged<KSOptions>.fromOpaque(opaque).takeUnretainedValue().filter(log: log)
        }
    }()

    weak var delegate: MEPlayerDelegate?
    public init(url: URL, options: KSOptions) {
        self.url = url
        self.options = options
        videoDecodingPaused = options.startWithVideoDecodingPaused
        runtimeMaxBufferDuration = options.maxBufferDuration
        runtimeMaxBufferBytes = options.maxBufferBytes
        operationQueue.name = "KSPlayer_" + String(describing: self).components(separatedBy: ".").last!
        operationQueue.maxConcurrentOperationCount = 1
        operationQueue.qualityOfService = .userInteractive
        _ = MEPlayerItem.onceInitial
    }

    func select(track: some MediaPlayerTrack, prepareAudioOutput: ((AVAudioFormat?) -> Void)? = nil) -> TrackSelectionResult {
        guard !track.isEnabled, let assetTrack = track as? FFmpegAssetTrack else { return .ignored }
        assetTracks.filter { $0.mediaType == track.mediaType }.forEach { $0.isEnabled = $0 === assetTrack }
        lifecycleLock.lock()
        tracksDiscardDirty = true
        lifecycleLock.unlock()
        if assetTrack.mediaType == .audio, let audioTrack {
            lifecycleLock.lock()
            let seamless = !shutdownRequested && sourceState != .failed &&
                [.reading, .paused, .finished].contains(sourceState) && pendingSeek == nil && activeSeek == nil &&
                !videoDecodingPaused && (videoTrack is AsyncPlayerItemTrack<VideoVTBFrame>) && seekable
            guard seamless else { lifecycleLock.unlock(); seek(time: currentPlaybackTime) { _ in }; return .fullSeek(videoChanged: false) }
            audioInputGeneration &+= 1
            let nextAudioGen = audioInputGeneration
            audioTrack.prepareForTrackSwitch(generation: nextAudioGen, targetTrackID: assetTrack.trackID)
            (audioTrack as? AsyncPlayerItemTrack<AudioFrame>)?.prepareForAudioTrackSwitch()
            clockLock.withLock { state in
                state.isAudioStalled = true
                state.audioUnderrunFrozen = false
                state.acceptsAudio = false
                state.audioClock.time = state.videoClock.time
                state.clockGeneration &+= 1
            }
            lifecycleLock.unlock()
            prepareAudioOutput?(assetTrack.audioDescriptor?.audioFormat)
            lifecycleLock.lock()
            if audioInputGeneration == nextAudioGen && !shutdownRequested && sourceState != .failed && self.audioTrack != nil {
                clockLock.withLock { $0.acceptsAudio = true }
                if [.reading, .paused, .finished].contains(sourceState) && pendingSeek == nil && activeSeek == nil {
                    pendingAudioSwitch = AudioTrackSwitchRequest(targetTrackID: assetTrack.trackID, audioGeneration: nextAudioGen)
                    interruptRequested = true
                    if sourceState == .finished {
                        videoTrack?.isEndOfFile = false
                        state = .reading
                        read()
                    }
                }
            }
            lifecycleLock.unlock()
            wakeReadThread()
            return .audioSeamless
        }
        if assetTrack.mediaType == .video {
            let rotation = assetTrack.rotation
            if rotation > 0, options.autoRotate {
                if abs(rotation - 90) <= 1 {
                    videoRotationDegrees = 90
                } else if abs(rotation - 180) <= 1 {
                    videoRotationDegrees = 180
                } else if abs(rotation - 270) <= 1 {
                    videoRotationDegrees = 270
                } else {
                    videoRotationDegrees = 0
                }
            } else {
                videoRotationDegrees = 0
            }
            naturalSize = abs(rotation - 90) <= 1 || abs(rotation - 270) <= 1 ? assetTrack.naturalSize.reverse : assetTrack.naturalSize
            videoTrack?.outputRenderQueue.fps = assetTrack.nominalFrameRate
            findBestAudio(videoTrack: assetTrack)
            seek(time: currentPlaybackTime) { _ in }
            return .fullSeek(videoChanged: true)
        }
        if assetTrack.mediaType == .subtitle {
            if assetTrack.isImageSubtitle && options.isSeekImageSubtitle { seek(time: currentPlaybackTime) { _ in }; return .fullSeek(videoChanged: false) }
        }
        return .ignored
    }

    private func openThread() {
        guard state != .closed else { return }
        avformat_close_input(&self.formatCtx)
        formatCtx = avformat_alloc_context()
        guard let formatCtx else {
            error = NSError(errorCode: .formatCreate)
            return
        }
        var interruptCB = AVIOInterruptCB()
        interruptCB.opaque = Unmanaged.passUnretained(self).toOpaque()
        interruptCB.callback = { ctx -> Int32 in
            guard let ctx else {
                return 0
            }
            let item = Unmanaged<MEPlayerItem>.fromOpaque(ctx).takeUnretainedValue()
            item.lifecycleLock.lock()
            defer { item.lifecycleLock.unlock() }
            return item.interruptRequested || item.shutdownRequested || item.sourceState == .failed ? 1 : 0
        }
        formatCtx.pointee.interrupt_callback = interruptCB
        // avformat_close_input这个函数会调用io_close2。但是自定义协议是不会调用io_close2这个函数
//        formatCtx.pointee.io_close2 = { _, _ -> Int32 in
//            0
//        }
        let inputFormat: UnsafePointer<AVInputFormat>?
        if let name = options.inputFormat {
            guard let selected = av_find_input_format(name) else {
                error = .init(errorCode: .formatOpenInput)
                return
            }
            inputFormat = selected
        } else {
            inputFormat = nil
        }
        var inputOptions = options.formatContextOptions
        if options.inputFormat == "hls" {
            inputOptions["allowed_extensions"] = "ALL"
            inputOptions["allowed_segment_extensions"] = "ALL"
            inputOptions["extension_picky"] = 0
        }
        var avOptions = inputOptions.avOptions
        if let pb = options.process(url: url) {
            // 如果要自定义协议的话，那就用avio_alloc_context，对formatCtx.pointee.pb赋值
            formatCtx.pointee.pb = pb.getContext()
        }
        let urlString: String
        if url.isFileURL {
            urlString = url.path
        } else {
            urlString = url.absoluteString
        }
        formatCtx.pointee.error_recognition = AV_EF_CRCCHECK | AV_EF_BITSTREAM | AV_EF_BUFFER | AV_EF_CAREFUL | AV_EF_EXPLODE
        var result = avformat_open_input(&self.formatCtx, urlString, inputFormat, &avOptions)
        av_dict_free(&avOptions)
        guard state != .closed else { return }
        guard result == 0 else {
            error = .init(errorCode: .formatOpenInput, avErrorCode: result)
            avformat_close_input(&self.formatCtx)
            return
        }
        options.openTime = CACurrentMediaTime()
        formatCtx.pointee.flags |= AVFMT_FLAG_GENPTS
        if options.nobuffer {
            formatCtx.pointee.flags |= AVFMT_FLAG_NOBUFFER
        }
        if let probesize = options.probesize {
            formatCtx.pointee.probesize = probesize
        }
        if let maxAnalyzeDuration = options.maxAnalyzeDuration {
            formatCtx.pointee.max_analyze_duration = maxAnalyzeDuration
        }
        result = avformat_find_stream_info(formatCtx, nil)
        guard state != .closed else { return }
        if let ioError = formatCtx.pointee.pb?.pointee.error, ioError < 0, ioError != AVError.eof.code {
            result = ioError
        }
        guard result == 0 else {
            error = .init(errorCode: .formatFindStreamInfo, avErrorCode: result)
            avformat_close_input(&self.formatCtx)
            return
        }
        // FIXME: hack, ffplay maybe should not use avio_feof() to test for the end
        formatCtx.pointee.pb?.pointee.eof_reached = 0
        let flags = formatCtx.pointee.iformat.pointee.flags
        maxFrameDuration = flags & AVFMT_TS_DISCONT == AVFMT_TS_DISCONT ? 10.0 : 3600.0
        options.findTime = CACurrentMediaTime()
        options.formatName = String(cString: formatCtx.pointee.iformat.pointee.name)
        seekByBytes = !options.isAccurateSeek && (flags & AVFMT_NO_BYTE_SEEK == 0) &&
            (flags & AVFMT_TS_DISCONT != 0) && options.formatName != "ogg"
        if formatCtx.pointee.start_time != Int64.min {
            startTime = CMTime(value: formatCtx.pointee.start_time, timescale: AV_TIME_BASE)
            withClockState { $0.videoClock.time = startTime; $0.audioClock.time = startTime }
        }
        duration = TimeInterval(max(formatCtx.pointee.duration, 0)) / TimeInterval(AV_TIME_BASE)
        fileSize = Double(formatCtx.pointee.bit_rate) * duration / 8
        createCodec(formatCtx: formatCtx)
        guard state != .closed else { return }
        if formatCtx.pointee.nb_chapters > 0 {
            chapters.removeAll()
            for i in 0 ..< formatCtx.pointee.nb_chapters {
                if let chapter = formatCtx.pointee.chapters[Int(i)]?.pointee {
                    guard chapter.time_base.num > 0, chapter.time_base.den > 0,
                          chapter.start != Int64.min, chapter.end != Int64.min else { continue }
                    let timeBase = Timebase(chapter.time_base)
                    let start = timeBase.cmtime(for: chapter.start).seconds
                    let end = timeBase.cmtime(for: chapter.end).seconds
                    let metadata = toDictionary(chapter.metadata)
                    let title = metadata["title"] ?? ""
                    if let value = Chapter.playbackTimeline(start: start, end: end, title: title,
                                                          origin: startTime.seconds, duration: duration) {
                        chapters.append(value)
                    }
                }
            }
        }

        if let outputURL = options.outputURL {
            startRecord(url: outputURL)
        }
        if videoTrack == nil, audioTrack == nil {
            error = .init(errorCode: .videoTracksUnplayable)
        } else {
            lifecycleLock.lock()
            guard !shutdownRequested, sourceState != .failed else { lifecycleLock.unlock(); return }
            updateSourceStateLocked(.opened)
            read()
            lifecycleLock.unlock()
            delegate?.sourceDidOpened()
        }
    }

    func startRecord(url: URL) {
        stopRecord()
        let filename = url.isFileURL ? url.path : url.absoluteString
        var ret = avformat_alloc_output_context2(&outputFormatCtx, nil, nil, filename)
        guard let outputFormatCtx, let formatCtx else {
            KSLog(NSError(errorCode: .formatOutputCreate, avErrorCode: ret))
            return
        }
        var index = 0
        var audioIndex: Int?
        var videoIndex: Int?
        let formatName = outputFormatCtx.pointee.oformat.pointee.name.flatMap { String(cString: $0) }
        for i in 0 ..< Int(formatCtx.pointee.nb_streams) {
            if let inputStream = formatCtx.pointee.streams[i] {
                // Same NULL-codecpar hazard as FFmpegAssetTrack.init(stream:);
                // this loop also visits every stream in the container.
                guard let inputCodecpar = inputStream.pointee.codecpar else { continue }
                let codecType = inputCodecpar.pointee.codec_type
                if [AVMEDIA_TYPE_AUDIO, AVMEDIA_TYPE_VIDEO, AVMEDIA_TYPE_SUBTITLE].contains(codecType) {
                    if codecType == AVMEDIA_TYPE_AUDIO {
                        if let audioIndex {
                            streamMapping[i] = audioIndex
                            continue
                        } else {
                            audioIndex = index
                        }
                    } else if codecType == AVMEDIA_TYPE_VIDEO {
                        if let videoIndex {
                            streamMapping[i] = videoIndex
                            continue
                        } else {
                            videoIndex = index
                        }
                    }
                    if let outStream = avformat_new_stream(outputFormatCtx, nil) {
                        streamMapping[i] = index
                        index += 1
                        avcodec_parameters_copy(outStream.pointee.codecpar, inputStream.pointee.codecpar)
                        if codecType == AVMEDIA_TYPE_SUBTITLE, formatName == "mp4" || formatName == "mov" {
                            outStream.pointee.codecpar.pointee.codec_id = AV_CODEC_ID_MOV_TEXT
                        }
                        if inputStream.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_HEVC {
                            outStream.pointee.codecpar.pointee.codec_tag = CMFormatDescription.MediaSubType.hevc.rawValue.bigEndian
                        } else {
                            outStream.pointee.codecpar.pointee.codec_tag = 0
                        }
                    }
                }
            }
        }
        avio_open(&(outputFormatCtx.pointee.pb), filename, AVIO_FLAG_WRITE)
        ret = avformat_write_header(outputFormatCtx, nil)
        guard ret >= 0 else {
            KSLog(NSError(errorCode: .formatWriteHeader, avErrorCode: ret))
            avformat_close_input(&self.outputFormatCtx)
            return
        }
        outputPacket = av_packet_alloc()
    }

    private func createCodec(formatCtx: UnsafeMutablePointer<AVFormatContext>) {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard !shutdownRequested else { return }
        allPlayerItemTracks.removeAll()
        assetTracks.removeAll()
        videoAdaptation = nil
        videoTrack = nil
        setAudioTrack(nil)
        videoRotationDegrees = 0
        withClockState { state in
            state.acceptsAudio = false
            state.isAudioStalled = true
            state.audioUnderrunFrozen = false
            state.audioClock.isFrozen = false
            state.clockGeneration &+= 1
        }
        videoAudioTracks.removeAll()
        assetTracks = (0 ..< Int(formatCtx.pointee.nb_streams)).compactMap { i in
            if let coreStream = formatCtx.pointee.streams[i] {
                coreStream.pointee.discard = AVDISCARD_ALL
                if let assetTrack = FFmpegAssetTrack(stream: coreStream) {
                    assetTrack.codecDelegate = self
                    if assetTrack.mediaType == .subtitle {
                        let subtitle = SyncPlayerItemTrack<SubtitleFrame>(mediaType: .subtitle, frameCapacity: 255, options: options)
                        subtitle.delegate = self
                        assetTrack.subtitle = subtitle
                        allPlayerItemTracks.append(subtitle)
                    }
                    assetTrack.seekByBytes = seekByBytes
                    return assetTrack
                }
            }
            return nil
        }
        var videoIndex: Int32 = -1
        if !options.videoDisable {
            let videos = assetTracks.filter { $0.mediaType == .video }
            let wantedStreamNb: Int32
            if !videos.isEmpty, let index = options.wantedVideo(tracks: videos) {
                wantedStreamNb = videos[index].trackID
            } else {
                wantedStreamNb = -1
            }
            videoIndex = av_find_best_stream(formatCtx, AVMEDIA_TYPE_VIDEO, wantedStreamNb, -1, nil, 0)
            if let first = videos.first(where: { $0.trackID == videoIndex }) {
                first.isEnabled = true
                let rotation = first.rotation
                if rotation > 0, options.autoRotate {
                    if abs(rotation - 90) <= 1 {
                        videoRotationDegrees = 90
                    } else if abs(rotation - 180) <= 1 {
                        videoRotationDegrees = 180
                    } else if abs(rotation - 270) <= 1 {
                        videoRotationDegrees = 270
                    } else if abs(rotation) > 1 {
                        options.hardwareDecode = false
                        options.videoFilters.append("rotate=\(rotation)*PI/180")
                    }
                }
                naturalSize = abs(rotation - 90) <= 1 || abs(rotation - 270) <= 1 ? first.naturalSize.reverse : first.naturalSize
                options.process(assetTrack: first)
                let frameCapacity = options.videoFrameMaxCount(fps: first.nominalFrameRate, naturalSize: naturalSize, isLive: duration == 0)
                let track = options.syncDecodeVideo ? SyncPlayerItemTrack<VideoVTBFrame>(mediaType: .video, frameCapacity: frameCapacity, options: options) : AsyncPlayerItemTrack<VideoVTBFrame>(mediaType: .video, frameCapacity: frameCapacity, options: options)
                track.outputRenderQueue.fps = first.nominalFrameRate
                track.delegate = self
                allPlayerItemTracks.append(track)
                if videoDecodingPaused { track.setDecodingPaused(true) }
                videoTrack = track
                if first.codecpar.codec_id != AV_CODEC_ID_MJPEG {
                    videoAudioTracks.append(track)
                }
                let bitRates = videos.map(\.bitRate).filter {
                    $0 > 0
                }
                if bitRates.count > 1, options.videoAdaptable {
                    let bitRateState = VideoAdaptationState.BitRateState(bitRate: first.bitRate, time: CACurrentMediaTime())
                    videoAdaptation = VideoAdaptationState(bitRates: bitRates.sorted(by: <), duration: duration, fps: first.nominalFrameRate, bitRateStates: [bitRateState])
                }
            }
        }

        let audios = assetTracks.filter { $0.mediaType == .audio }
        let wantedStreamNb: Int32
        if !audios.isEmpty, let index = options.wantedAudio(tracks: audios) {
            wantedStreamNb = audios[index].trackID
        } else {
            wantedStreamNb = -1
        }
        let index = av_find_best_stream(formatCtx, AVMEDIA_TYPE_AUDIO, wantedStreamNb, videoIndex, nil, 0)
        if let first = audios.first(where: {
            index > 0 ? $0.trackID == index : true
        }), first.codecpar.codec_id != AV_CODEC_ID_NONE {
            first.isEnabled = true
            options.process(assetTrack: first)
            // 音频要比较所有的音轨，因为truehd的fps是1200，跟其他的音轨差距太大了
            let fps = audios.map(\.nominalFrameRate).max() ?? 44
            let frameCapacity = options.audioFrameMaxCount(fps: fps, channelCount: Int(first.audioDescriptor?.audioFormat.channelCount ?? 2))
            let track = options.syncDecodeAudio ? SyncPlayerItemTrack<AudioFrame>(mediaType: .audio, frameCapacity: frameCapacity, options: options) : AsyncPlayerItemTrack<AudioFrame>(mediaType: .audio, frameCapacity: frameCapacity, options: options)
            track.outputRenderQueue.fps = first.nominalFrameRate
            track.delegate = self
            allPlayerItemTracks.append(track)
            setAudioTrack(track)
            videoAudioTracks.append(track)
            withClockState { $0.isAudioStalled = false; $0.acceptsAudio = true; $0.audioUnderrunFrozen = false }
        }
        lifecycleLock.lock()
        tracksDiscardDirty = false
        lifecycleLock.unlock()
        assetTracks.forEach { $0.applyDiscardToStream() }
    }

    private func read() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard !shutdownRequested, !readLoopRunning else { return }
        let op = BlockOperation()
        op.addExecutionBlock { [weak self, weak op] in
            guard let self, let op else { return }
            Thread.current.name = (self.operationQueue.name ?? "") + "_read"
            Thread.current.stackSize = KSOptions.stackSize
            self.readThread(for: op)
        }
        readOperation = op
        readLoopRunning = true
        op.queuePriority = .veryHigh
        op.qualityOfService = .userInteractive
        operationQueue.addOperation(op)
    }

    private func readThread(for op: BlockOperation) {
        defer {
            lifecycleLock.lock()
            if self.readOperation === op { readLoopRunning = false }
            let abandoned = sourceState == .failed ? pendingSeek : nil
            if abandoned != nil { pendingSeek = nil }
            lifecycleLock.unlock()
            if let abandoned { DispatchQueue.main.async { abandoned.completion(false) } }
        }
        lifecycleLock.lock()
        let needsInitialStartSeek = sourceState == .opened && pendingSeek == nil && !shutdownRequested && options.startPlayTime > 0
        let initialStartTime = options.startPlayTime
        let initialVideoGen = inputGeneration
        let initialAudioGen = audioInputGeneration
        if sourceState == .opened && !needsInitialStartSeek && pendingSeek == nil && !shutdownRequested {
            updateSourceStateLocked(.reading)
        }
        lifecycleLock.unlock()

        if needsInitialStartSeek {
            let timestamp = Int64((initialStartTime + startTime.seconds) * Double(AV_TIME_BASE))
            let result = options.isAccurateSeek
                ? av_seek_frame(formatCtx, -1, timestamp, AVSEEK_FLAG_BACKWARD)
                : avformat_seek_file(formatCtx, -1, Int64.min, timestamp, Int64.max, options.seekFlags)
            lifecycleLock.lock()
            let superseded = pendingSeek != nil || shutdownRequested ||
                [.seeking, .seekCancelled, .closed, .failed].contains(sourceState)
            if !superseded {
                if result < 0 {
                    lifecycleLock.unlock()
                    error = .init(errorCode: .readFrame, avErrorCode: result)
                    return
                }
                let seekTime = CMTime(seconds: initialStartTime + startTime.seconds, preferredTimescale: 1000)
                clockLock.withLock { state in
                    state.videoClock.time = seekTime
                    state.audioClock.time = seekTime
                }
                allPlayerItemTracks.forEach {
                    $0.seek(time: initialStartTime + startTime.seconds,
                            generation: $0.mediaType == .audio ? initialAudioGen : initialVideoGen)
                }
                if sourceState == .opened { updateSourceStateLocked(.reading) }
            }
            lifecycleLock.unlock()
        }
        if state == .reading {
            updateCapacityTimerState()
        }
        allPlayerItemTracks.forEach { $0.decode() }
        while true {
            lifecycleLock.lock()
            let shouldContinue = [.paused, .seekCancelled, .seeking, .reading].contains(sourceState) || pendingAudioSwitch != nil
            if !shouldContinue {
                if self.readOperation === op { readLoopRunning = false }
                lifecycleLock.unlock()
                break
            }
            lifecycleLock.unlock()

            condition.lock()
            while (state == .paused || state == .seekCancelled) && !hasPendingAudioSwitch {
                condition.wait()
            }
            condition.unlock()
            if state == .seeking {
                performPendingSeek()
            } else if hasPendingAudioSwitch {
                performPendingAudioSwitch()
            } else if state == .reading {
                autoreleasepool { _ = reading() }
                if shouldPauseReading() && !hasPendingAudioSwitch { pause() }
            }
        }
    }

    private func performPendingAudioSwitch() {
        lifecycleLock.lock()
        guard let request = pendingAudioSwitch, !shutdownRequested, sourceState != .failed else {
            lifecycleLock.unlock()
            return
        }
        if pendingSeek != nil {
            pendingAudioSwitch = nil
            activeVideoSpliceTimestamp = nil
            lifecycleLock.unlock()
            return
        }
        tracksDiscardDirty = false
        interruptRequested = false
        lifecycleLock.unlock()
        assetTracks.forEach { $0.applyDiscardToStream() }

        let liveVideoAbs = clockSnapshot().videoClock.time.seconds
        let splice = (videoTrack as? AsyncPlayerItemTrack<VideoVTBFrame>)?.prepareAudioSwitchVideoSplice(minTime: liveVideoAbs + 0.5, currentTime: liveVideoAbs)
        guard let splice else {
            lifecycleLock.lock()
            pendingAudioSwitch = nil
            activeVideoSpliceTimestamp = nil
            lifecycleLock.unlock()
            seek(time: currentPlaybackTime) { [weak self] _ in self?.onAudioSwitchFallbackSeek?() }
            return
        }
        avformat_flush(formatCtx)
        formatCtx?.pointee.pb?.pointee.error = 0
        formatCtx?.pointee.pb?.pointee.eof_reached = 0
        let seekTs = Int64(max(startTime.seconds, clockSnapshot().videoClock.time.seconds) * Double(AV_TIME_BASE))
        let result = av_seek_frame(formatCtx, -1, seekTs, AVSEEK_FLAG_BACKWARD)
        lifecycleLock.lock()
        guard !shutdownRequested, sourceState != .failed, pendingSeek == nil else {
            pendingAudioSwitch = nil
            activeVideoSpliceTimestamp = nil
            lifecycleLock.unlock()
            return
        }
        guard pendingAudioSwitch?.audioGeneration == request.audioGeneration else {
            lifecycleLock.unlock()
            return
        }
        pendingAudioSwitch = nil
        interruptRequested = false
        if result < 0 {
            activeVideoSpliceTimestamp = nil
            lifecycleLock.unlock()
            seek(time: currentPlaybackTime) { [weak self] _ in self?.onAudioSwitchFallbackSeek?() }
            return
        }
        let freshVideoAbs = clockSnapshot().videoClock.time.seconds
        audioTrack?.updateSeekTimeForTrackSwitch(freshVideoAbs, expectedGeneration: request.audioGeneration)
        videoTrack?.isEndOfFile = false
        activeVideoSpliceTimestamp = splice.timestamp
        pendingDeferredReadError = nil
        state = .reading
        lifecycleLock.unlock()
        codecDidChangeCapacity()
    }

    private func performPendingSeek() {
        lifecycleLock.lock()
        guard let request = pendingSeek else {
            lifecycleLock.unlock()
            return
        }
        pendingSeek = nil
        activeSeek = request
        tracksDiscardDirty = false
        interruptRequested = request.cancelled
        lifecycleLock.unlock()

        assetTracks.forEach { $0.applyDiscardToStream() }
        // An interrupted AVIO read leaves a sticky error. Only its owning
        // input thread clears it, after that read has really returned. HLS's
        // read_seek also closes/reopens its child inputs and resets their AVIO.
        avformat_flush(formatCtx)
        formatCtx?.pointee.pb?.pointee.error = 0
        formatCtx?.pointee.pb?.pointee.eof_reached = 0
        let time = mainClock().time.seconds
        let increase: Int64
        let timestamp: Int64
        var flags = options.seekFlags
        if seekByBytes {
            flags |= AVSEEK_FLAG_BYTE
            let bytesPerSecond = Double(formatCtx?.pointee.bit_rate ?? 1_440_000) / 8
            increase = Int64((request.time + startTime.seconds - time) * bytesPerSecond)
            let clocks = clockSnapshot()
            var position = clocks.videoClock.position
            if position < 0 { position = clocks.audioClock.position }
            if position < 0 { position = avio_tell(formatCtx?.pointee.pb) }
            timestamp = position + increase
        } else {
            // Convert seconds once, rather than truncating the seconds first.
            timestamp = Int64((request.time + startTime.seconds) * Double(AV_TIME_BASE))
            increase = timestamp - Int64(time * Double(AV_TIME_BASE))
        }
        let minimum = increase > 0 ? timestamp - increase + 2 : Int64.min
        let maximum = increase < 0 ? timestamp - increase - 2 : Int64.max
        var result = options.isAccurateSeek
            ? av_seek_frame(formatCtx, -1, timestamp, AVSEEK_FLAG_BACKWARD)
            : avformat_seek_file(formatCtx, -1, minimum, timestamp, maximum, flags)
        lifecycleLock.lock()
        let canRetry = !request.cancelled && !shutdownRequested && sourceState != .failed
        lifecycleLock.unlock()
        if result < 0, canRetry, !options.isAccurateSeek, flags & AVSEEK_FLAG_BACKWARD != 0 {
            flags &= ~AVSEEK_FLAG_BACKWARD
            result = avformat_seek_file(formatCtx, -1, minimum, timestamp, maximum, flags)
        }

        lifecycleLock.lock()
        let success = result >= 0 && !request.cancelled && !shutdownRequested && sourceState != .failed
        activeSeek = nil
        if success {
            isSeek = true
            needsPlayableDelivery = true
            pendingDeferredReadError = nil
            withClockState { state in
                state.videoClock.time = CMTime(seconds: request.time + startTime.seconds, preferredTimescale: 1000)
                state.audioClock.time = state.videoClock.time
                state.isAudioStalled = true
                state.audioUnderrunFrozen = false
                state.acceptsAudio = audioTrack != nil
                state.clockGeneration &+= 1
            }
            allPlayerItemTracks.forEach { $0.seek(time: request.time + startTime.seconds, generation: $0.mediaType == .audio ? audioInputGeneration : inputGeneration) }
        }
        if pendingSeek == nil {
            interruptRequested = false
            // A cancelled/failed target must never resume feeding at its old
            // native offset. A subsequent seek can recover this same item.
            state = success ? .reading : .seekCancelled
        }
        lifecycleLock.unlock()
        if success { codecDidChangeCapacity() }
        DispatchQueue.main.async { request.completion(success) }
    }

    private func reading() -> Int32 {
        lifecycleLock.lock()
        guard sourceState == .reading, pendingAudioSwitch == nil else { lifecycleLock.unlock(); return 0 }
        let videoGen = inputGeneration
        let audioGen = audioInputGeneration
        let shouldApplyDiscard = tracksDiscardDirty
        if shouldApplyDiscard { tracksDiscardDirty = false }
        lifecycleLock.unlock()
        if shouldApplyDiscard { assetTracks.forEach { $0.applyDiscardToStream() } }
        let packet = Packet()
        lifecycleLock.lock()
        packet.decodeGeneration = videoGen
        lifecycleLock.unlock()
        guard let corePacket = packet.corePacket else {
            return 0
        }
        let readResult = av_read_frame(formatCtx, corePacket)
        lifecycleLock.lock()
        let stillReading = sourceState == .reading && pendingAudioSwitch == nil
        lifecycleLock.unlock()
        guard stillReading else { return readResult }
        if readResult == 0 {
            if let outputFormatCtx, let formatCtx {
                let index = Int(corePacket.pointee.stream_index)
                if let outputIndex = streamMapping[index],
                   let inputTb = formatCtx.pointee.streams[index]?.pointee.time_base,
                   let outputTb = outputFormatCtx.pointee.streams[outputIndex]?.pointee.time_base,
                   let outputPacket
                {
                    av_packet_ref(outputPacket, corePacket)
                    outputPacket.pointee.stream_index = Int32(outputIndex)
                    av_packet_rescale_ts(outputPacket, inputTb, outputTb)
                    outputPacket.pointee.pos = -1
                    let ret = av_interleaved_write_frame(outputFormatCtx, outputPacket)
                    if ret < 0 {
                        KSLog("can not av_interleaved_write_frame")
                    }
                }
            }
            if corePacket.pointee.size <= 0 {
                return 0
            }
            var encryptionSize = 0
            if av_packet_get_side_data(corePacket, AV_PKT_DATA_ENCRYPTION_INFO, &encryptionSize) != nil {
                error = .init(errorCode: .decryptionFailed)
                return AVError.invalidData.code
            }
            let first = assetTracks.first { $0.trackID == corePacket.pointee.stream_index }
            if let first, first.isEnabled || (first.mediaType == .subtitle && !first.isImageSubtitle) {
                // 区间无缝循环触发（与下方 isLoopPlay EOF 触发平行）：
                // packet PTS 越过 loopRange.upperBound 即把 audio/video track 切到 loopModel，
                // av_seek_frame 回 lowerBound——后续 packet 进 loopPacketQueue，等当前
                // packetQueue 播完由 codecDidFinished swap，实现区间无 decode-forward 循环。
                //
                // 触发判断只看 audio/video 的 isLoopModel：subtitle 用 SyncPlayerItemTrack，
                // 没有 loopPacketQueue 与 swap，其 isLoopModel 一旦被置 true 也没有路径翻回 false——
                // 用 allPlayerItemTracks.allSatisfy 会让带内嵌字幕的视频在第二圈无法重触发。
                if let loopRange = options.loopRange,
                   !options.isLoopPlay,
                   first.mediaType == .video || first.mediaType == .audio,
                   corePacket.pointee.pts != .min,  // AV_NOPTS_VALUE
                   audioTrack?.isLoopModel != true,
                   videoTrack?.isLoopModel != true
                {
                    let tb = first.timebase
                    let pktPlaybackSec = Double(corePacket.pointee.pts) * Double(tb.num) / Double(tb.den) - startTime.seconds
                    if pktPlaybackSec > loopRange.upperBound {
                        audioTrack?.isLoopModel = true
                        videoTrack?.isLoopModel = true
                        let target = startTime + CMTime(seconds: loopRange.lowerBound, preferredTimescale: CMTimeScale(AV_TIME_BASE))
                        _ = av_seek_frame(formatCtx, -1, target.value, AVSEEK_FLAG_BACKWARD)
                        return readResult  // 当前 packet 已越界，丢弃；下一次 read 从 lowerBound 关键帧开始
                    }
                }
                packet.assetTrack = first
                packet.decodeGeneration = first.mediaType == .audio ? audioGen : videoGen
                if first.mediaType == .video {
                    lifecycleLock.lock()
                    var discardPacket = false
                    if let spliceTs = activeVideoSpliceTimestamp {
                        discardPacket = packet.timestamp == Int64.min || packet.timestamp < spliceTs || !packet.isKeyFrame
                        if !discardPacket { activeVideoSpliceTimestamp = nil }
                    }
                    lifecycleLock.unlock()
                    if discardPacket { return readResult }
                    guard !isVideoDecodingPaused else { return readResult }
                    if options.readVideoTime == 0 {
                        options.readVideoTime = CACurrentMediaTime()
                    }
                    videoTrack?.putPacket(packet: packet)
                } else if first.mediaType == .audio {
                    if options.readAudioTime == 0 {
                        options.readAudioTime = CACurrentMediaTime()
                    }
                    audioTrack?.putPacket(packet: packet)
                } else {
                    first.subtitle?.putPacket(packet: packet)
                }
            }
        } else {
            if readResult == AVError.eof.code || avio_feof(formatCtx?.pointee.pb) > 0 {
                lifecycleLock.lock()
                pendingAudioSwitch = nil
                activeVideoSpliceTimestamp = nil
                lifecycleLock.unlock()
                if options.isLoopPlay, allPlayerItemTracks.allSatisfy({ !$0.isLoopModel }) {
                    allPlayerItemTracks.forEach { $0.isLoopModel = true }
                    _ = av_seek_frame(formatCtx, -1, startTime.value, AVSEEK_FLAG_BACKWARD)
                } else {
                    allPlayerItemTracks.forEach { $0.isEndOfFile = true }
                    state = .finished
                }
            } else {
                //                        if IS_AVERROR_INVALIDDATA(readResult)
                let readError = NSError(errorCode: .readFrame, avErrorCode: readResult)
                lifecycleLock.lock()
                let canDrain = !isFirst && activeCapacityTracks.contains { $0.packetCount > 0 || $0.frameCount > 0 }
                if canDrain {
                    pendingDeferredReadError = readError
                    videoAudioTracks.forEach { $0.isEndOfFile = true }
                    state = .finished
                } else {
                    pendingAudioSwitch = nil
                    activeVideoSpliceTimestamp = nil
                    error = readError
                }
                lifecycleLock.unlock()
            }
        }
        return readResult
    }

    private func pause() {
        condition.lock()
        defer { condition.unlock() }
        if state == .reading && !hasPendingAudioSwitch {
            state = .paused
        }
    }

    private func resume() {
        condition.lock()
        defer { condition.unlock() }
        if state == .paused {
            state = .reading
            condition.signal()
        }
    }
}

// MARK: MediaPlayback

extension MEPlayerItem: MediaPlayback {
    var seekable: Bool {
        guard let formatCtx else {
            return false
        }
        var seekable = true
        if let ioContext = formatCtx.pointee.pb {
            seekable = ioContext.pointee.seekable > 0
        }
        return seekable
    }

    public func prepareToPlay() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard !shutdownRequested, openOperation == nil else { return }
        needsPlayableDelivery = true
        state = .opening
        openOperation = BlockOperation { [weak self] in
            guard let self else { return }
            Thread.current.name = (self.operationQueue.name ?? "") + "_open"
            Thread.current.stackSize = KSOptions.stackSize
            self.openThread()
        }
        openOperation?.queuePriority = .veryHigh
        openOperation?.qualityOfService = .userInteractive
        if let openOperation {
            operationQueue.addOperation(openOperation)
        }
    }

    public func shutdown() {
        shutdown(completion: {})
    }

    /// Completion follows the input operation, decoder queues and native
    /// decompression callbacks, not merely submission of a close operation.
    func shutdown(completion: @escaping () -> Void) {
        lifecycleLock.lock()
        if shutdownFinished {
            lifecycleLock.unlock()
            DispatchQueue.main.async(execute: completion)
            return
        }
        shutdownCompletions.append(completion)
        guard !shutdownRequested else {
            lifecycleLock.unlock()
            return
        }
        shutdownRequested = true
        pendingAudioSwitch = nil
        activeVideoSpliceTimestamp = nil
        state = .closed
        let tracks = allPlayerItemTracks
        activeSeek?.cancelled = true
        let cancelledSeek = pendingSeek
        pendingSeek = nil
        // Wake bounded decoder queues before waiting for the read operation;
        // synchronous decoding may be blocked on a full output queue.
        tracks.forEach { $0.shutdown() }
        // 故意循环引用。等结束了。才释放
        let closeOperation = BlockOperation {
            Thread.current.name = (self.operationQueue.name ?? "") + "_close"
            self.capacityQueue.sync {
                self.capacityClosed = true
                self.stopCapacityTimerOnCapacityQueue(invalidate: true)
                self.lastDeliveredCapacity = nil
            }
            tracks.forEach { $0.shutdownAndWait() }
            self.assetTracks.forEach {
                $0.closedCaptionsTrack?.subtitle?.shutdownAndWait()
                $0.detachFromStream()
            }
            self.allPlayerItemTracks.removeAll()
            self.videoAudioTracks.removeAll()
            self.videoTrack = nil
            self.setAudioTrack(nil)
            self.withClockState { $0.acceptsAudio = false; $0.audioUnderrunFrozen = false; $0.audioClock.isFrozen = false }
            self.assetTracks.removeAll()
            av_packet_free(&self.outputPacket)
            self.stopRecord()
            KSLog("清空formatCtx")
            // 自定义的协议才会av_class为空
            if let formatCtx = self.formatCtx, (formatCtx.pointee.flags & AVFMT_FLAG_CUSTOM_IO) != 0, let opaque = formatCtx.pointee.pb.pointee.opaque {
                let value = Unmanaged<AbstractAVIOContext>.fromOpaque(opaque).takeRetainedValue()
                value.close()
            }
            // 不要自己来释放pb。不然第二次播放同一个url会出问题
//            self.formatCtx?.pointee.pb = nil
            self.formatCtx?.pointee.interrupt_callback.opaque = nil
            self.formatCtx?.pointee.interrupt_callback.callback = immediateInterrupt
            avformat_close_input(&self.formatCtx)
            avformat_close_input(&self.outputFormatCtx)
            self.duration = 0
        }
        closeOperation.completionBlock = {
            self.capacityQueue.sync {
                self.capacityClosed = true
                self.stopCapacityTimerOnCapacityQueue(invalidate: true)
                self.lastDeliveredCapacity = nil
            }
            self.lifecycleLock.lock()
            self.shutdownFinished = true
            self.closeOperation = nil
            self.openOperation = nil
            self.readOperation = nil
            let completions = self.shutdownCompletions
            self.shutdownCompletions.removeAll()
            self.lifecycleLock.unlock()
            DispatchQueue.main.async {
                cancelledSeek?.completion(false)
                completions.forEach { $0() }
            }
        }
        closeOperation.queuePriority = .veryHigh
        closeOperation.qualityOfService = .userInteractive
        if let readOperation {
            readOperation.cancel()
            closeOperation.addDependency(readOperation)
        } else if let openOperation {
            openOperation.cancel()
            closeOperation.addDependency(openOperation)
        }
        self.closeOperation = closeOperation
        operationQueue.addOperation(closeOperation)
        lifecycleLock.unlock()
        condition.lock()
        condition.broadcast()
        condition.unlock()
    }

    func stopRecord() {
        if let outputFormatCtx {
            av_write_trailer(outputFormatCtx)
        }
    }

    public func seek(time: TimeInterval, completion: @escaping ((Bool) -> Void)) {
        seek(time: time, resumeVideoDecoding: false, completion: completion)
    }

    public func seek(time: TimeInterval, resumeVideoDecoding: Bool, completion: @escaping ((Bool) -> Void)) {
        lifecycleLock.lock()
        let previousState = sourceState
        guard !shutdownRequested, time.isFinite,
              [.opened, .reading, .paused, .finished, .seeking, .seekCancelled].contains(previousState) else {
            lifecycleLock.unlock()
            DispatchQueue.main.async { completion(false) }
            return
        }
        let target = max(0, time)
        let targetAbs = target + startTime.seconds
        let tracks = activeCapacityTracks
        if previousState != .opened, !resumeVideoDecoding, target > currentPlaybackTime, !tracks.isEmpty, pendingSeek == nil, activeSeek == nil,
           tracks.allSatisfy({ $0.canSeekInBuffer(to: targetAbs) }) {
            if seekInBuffer(to: targetAbs, tracks: tracks) {
                pendingDeferredReadError = nil
                isSeek = true
                needsPlayableDelivery = true
                let shouldResume = !shouldPauseReading()
                lifecycleLock.unlock()
                capacityQueue.async { [weak self] in self?.lastDeliveredCapacity = nil }
                if shouldResume { resume() } else { updateCapacityTimerState() }
                scheduleCapacityChange()
                DispatchQueue.main.async { completion(true) }
                return
            }
        }
        if let previous = pendingSeek {
            // This request never entered native code. An active request, in
            // contrast, retains its own callback until performPendingSeek exits.
            DispatchQueue.main.async { previous.completion(false) }
        }
        activeSeek?.cancelled = true
        pendingSeek = SeekRequest(time: max(0, time), completion: completion)
        interruptRequested = true
        inputGeneration &+= 1
        audioInputGeneration &+= 1
        pendingAudioSwitch = nil
        activeVideoSpliceTimestamp = nil
        needsPlayableDelivery = true
        state = .seeking
        withClockState { $0.isAudioStalled = true; $0.audioUnderrunFrozen = false; $0.clockGeneration &+= 1 }
        let resumedVideoTrack = resumeVideoDecoding ? videoTrack : nil
        if resumeVideoDecoding { videoDecodingPaused = false }
        allPlayerItemTracks.forEach { $0.seek(time: max(0, time) + startTime.seconds, generation: $0.mediaType == .audio ? audioInputGeneration : inputGeneration) }
        assetTracks.forEach {
            $0.closedCaptionsTrack?.subtitle?.seek(time: max(0, time) + startTime.seconds, generation: inputGeneration)
        }
        if previousState == .finished || !readLoopRunning { read() }
        lifecycleLock.unlock()
        capacityQueue.async { [weak self] in self?.lastDeliveredCapacity = nil }
        resumedVideoTrack?.setDecodingPaused(false)
        wakeReadThread()
    }

    /// Moves playback forward inside the already buffered window without
    /// touching the demuxer or the network.
    private func seekInBuffer(to targetAbs: TimeInterval, tracks: [PlayerItemTrackProtocol]) -> Bool {
        for track in tracks where !track.seekInBuffer(to: targetAbs) {
            return false
        }
        let absoluteTime = CMTime(seconds: targetAbs, preferredTimescale: CMTimeScale(AV_TIME_BASE))
        withClockState { state in
            state.videoClock.synchronize(time: absoluteTime, hostTime: CACurrentMediaTime(), force: true)
            state.audioClock.synchronize(time: absoluteTime, hostTime: CACurrentMediaTime(), force: true)
            state.isAudioStalled = true
            state.audioUnderrunFrozen = false
            state.clockGeneration &+= 1
        }
        allPlayerItemTracks.forEach { track in
            if track.mediaType == .subtitle {
                _ = track.seekInBuffer(to: targetAbs)
            }
        }
        return true
    }

    public func cancelSeek() {
        lifecycleLock.lock()
        if !shutdownRequested, [.opened, .reading, .paused, .finished, .seeking, .seekCancelled].contains(sourceState) {
            pendingSeek?.cancelled = true
            activeSeek?.cancelled = true
            interruptRequested = true
            inputGeneration &+= 1
            audioInputGeneration &+= 1
            pendingAudioSwitch = nil
            activeVideoSpliceTimestamp = nil
            if pendingSeek == nil, activeSeek == nil { state = .seekCancelled }
            allPlayerItemTracks.forEach { $0.seek(time: currentPlaybackTime + startTime.seconds, generation: $0.mediaType == .audio ? audioInputGeneration : inputGeneration) }
            assetTracks.forEach {
                $0.closedCaptionsTrack?.subtitle?.seek(time: currentPlaybackTime + startTime.seconds, generation: inputGeneration)
            }
        }
        lifecycleLock.unlock()
        wakeReadThread()
    }

    private func wakeReadThread() {
        condition.lock()
        condition.broadcast()
        condition.unlock()
    }

}

extension MEPlayerItem: CodecCapacityDelegate {
    func codecDidFail(error: Error) {
        lifecycleLock.lock()
        guard !shutdownRequested, sourceState != .failed else {
            lifecycleLock.unlock()
            return
        }
        // Only fixed KSPlayer errors cross the adapter boundary.
        let native = error as NSError
        self.error = native.domain == KSPlayerErrorDomain ? native : NSError(errorCode: .unknown)
        let tracks = allPlayerItemTracks
        lifecycleLock.unlock()
        tracks.forEach { $0.shutdown() }
        wakeReadThread()
    }

    private func scheduleCapacityChange() {
        let shouldSchedule = capacityNotifyLock.withLock { pending -> Bool in
            guard !pending else { return false }
            pending = true
            return true
        }
        guard shouldSchedule else { return }
        capacityQueue.async { [weak self] in
            guard let self else { return }
            self.capacityNotifyLock.withLock { $0 = false }
            self.evaluateCapacityOnCapacityQueue()
        }
    }

    func codecDidChangeCapacity() {
        scheduleCapacityChange()
    }

    private func evaluateCapacityOnCapacityQueue() {
        guard !capacityClosed else { return }
        lifecycleLock.lock()
        guard !shutdownRequested, [.reading, .paused, .finished].contains(sourceState) else {
            lifecycleLock.unlock()
            return
        }
        let tracks = activeCapacityTracks
        let currentIsFirst = isFirst
        let currentIsSeek = isSeek
        let seekInputGen = inputGeneration
        let wasPendingPlayable = needsPlayableDelivery || isFirst || isSeek
        let displayedFirstFrame = hasDisplayedFirstFrame
        lifecycleLock.unlock()

        let computed = options.playable(capacitys: tracks.map { $0 as CapacityProtocol },
                                        isFirst: currentIsFirst, isSeek: currentIsSeek)
        let currentBufferedEnd = bufferedEndTime
        let loadedTime = max(0, currentBufferedEnd - currentPlaybackTime)
        let progress = options.preferredForwardBufferDuration == 0
            ? 100 : loadedTime * 100.0 / options.preferredForwardBufferDuration
        let loadingState = LoadingState(loadedTime: loadedTime, progress: progress,
                                        packetCount: computed.packetCount, frameCount: computed.frameCount,
                                        isEndOfFile: computed.isEndOfFile, isPlayable: computed.isPlayable,
                                        isFirst: computed.isFirst, isSeek: computed.isSeek)

        let normalizedProgress: Int
        if loadingState.isPlayable || loadingState.progress.isInfinite {
            normalizedProgress = 100
        } else if loadingState.progress.isNaN {
            normalizedProgress = 0
        } else {
            normalizedProgress = min(100, max(0, Int(loadingState.progress)))
        }

        let shouldDeliver: Bool
        if let last = lastDeliveredCapacity {
            let stateChanged = last.isPlayable != loadingState.isPlayable
                || last.isFirst != loadingState.isFirst
                || last.isSeek != loadingState.isSeek
                || last.isEndOfFile != loadingState.isEndOfFile
            let progressChanged = !loadingState.isPlayable && last.normalizedProgress != normalizedProgress
            let bufferedMoved = abs(currentBufferedEnd - last.bufferedEndTime) >= 0.5
            let reachedDuration = duration > 0 && currentBufferedEnd >= duration && last.bufferedEndTime < duration
            let firstFramePending = loadingState.isFirst && !displayedFirstFrame && loadingState.frameCount > 0
            shouldDeliver = stateChanged || progressChanged || bufferedMoved || reachedDuration || firstFramePending
        } else {
            shouldDeliver = true
        }

        if shouldDeliver {
            lastDeliveredCapacity = CapacityDeliverySnapshot(
                isPlayable: loadingState.isPlayable,
                isFirst: loadingState.isFirst,
                isSeek: loadingState.isSeek,
                isEndOfFile: loadingState.isEndOfFile,
                normalizedProgress: normalizedProgress,
                bufferedEndTime: currentBufferedEnd
            )
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lifecycleLock.lock()
                let valid = !self.shutdownRequested && self.sourceState != .closed && self.sourceState != .failed
                self.lifecycleLock.unlock()
                guard valid else { return }
                self.delegate?.sourceDidChange(loadingState: loadingState)
            }
        }

        if loadingState.isPlayable {
            var deliveredPlayable = false
            lifecycleLock.lock()
            if !shutdownRequested,
               [.reading, .paused, .finished].contains(sourceState),
               pendingSeek == nil, activeSeek == nil,
               inputGeneration == seekInputGen {
                isFirst = false
                isSeek = false
                needsPlayableDelivery = false
                deliveredPlayable = true
            }
            lifecycleLock.unlock()
            if deliveredPlayable {
                if shouldPauseReading() {
                    adaptableVideo(loadingState: loadingState)
                    pause()
                } else if shouldResumeReading(loadingState: loadingState) {
                    resume()
                }
                if wasPendingPlayable {
                    updateCapacityTimerStateOnCapacityQueue()
                }
            }
        } else {
            lifecycleLock.lock()
            if !shutdownRequested {
                needsPlayableDelivery = true
            }
            lifecycleLock.unlock()
            if !wasPendingPlayable {
                updateCapacityTimerStateOnCapacityQueue()
            }
            resume()
            adaptableVideo(loadingState: loadingState)
        }
    }

    func codecDidFinished(track: some CapacityProtocol) {
        if track.mediaType == .audio {
            lifecycleLock.lock()
            withClockState { $0.isAudioStalled = true; $0.audioUnderrunFrozen = false; $0.acceptsAudio = false }
            lifecycleLock.unlock()
        }
        let allSatisfy = activeCapacityTracks.allSatisfy { $0.isEndOfFile && $0.frameCount == 0 && $0.packetCount == 0 }
        if allSatisfy {
            codecDidChangeCapacity()
            lifecycleLock.lock()
            let deferred = pendingDeferredReadError
            lifecycleLock.unlock()
            if let deferred {
                error = deferred
                return
            }
            // 区间循环 swap：当前 iteration 的 packet/frame 全播完，把 loopPacketQueue 切换为活动 queue。
            // 与 isLoopPlay 整文件循环的差异：
            // 1. 不调 delegate?.sourceDidFinished()——避免上层把 playbackState 翻成 .finished
            // 2. 不停 capacity timer——下一圈仍要继续工作
            // 3. 设 track.seekTime 让 decoder 丢弃 loopPacketQueue 头部不需要的预滚帧
            //
            // 判断条件用 audioTrack?.isLoopModel / videoTrack?.isLoopModel 而非 options.loopRange != nil：
            // 调用方中途清空 loopRange 时，若刚好处于"trigger 已发生 swap 还没发生"窗口内，
            // tracks 仍处 loopModel——此时若不走本分支，会掉到下方 delegate?.sourceDidFinished()
            // 把 playbackState 置为 .finished，且无法通过 play() 恢复（所有 track 已 EOF 无帧可解）。
            if !options.isLoopPlay && (audioTrack?.isLoopModel == true || videoTrack?.isLoopModel == true) {
                let trimSec: TimeInterval
                if let loopRange = options.loopRange {
                    // 仍在循环：trim 到 lowerBound（AVSEEK_FLAG_BACKWARD 落到 ≤ lowerBound 的关键帧，
                    // 不设 seekTime decoder 会把 lowerBound 之前的内容也播出来）
                    trimSec = loopRange.lowerBound + startTime.seconds
                } else {
                    // 已退出循环：trim 到当前播放点，让 decoder 跳过 loopPacketQueue 里
                    // lowerBound→当前位置 的预读，从当前位置接续往后播（避免回跳到 lowerBound）
                    trimSec = currentPlaybackTime + startTime.seconds
                }
                let trimTime = CMTime(seconds: trimSec, preferredTimescale: 1000)
                let now = CACurrentMediaTime()
                withClockState { state in
                    state.videoClock.synchronize(time: trimTime, hostTime: now, force: true)
                    state.audioClock.synchronize(time: trimTime, hostTime: now, force: true)
                    state.isAudioStalled = audioTrack == nil
                    if audioTrack == nil {
                        state.audioUnderrunFrozen = false
                        state.acceptsAudio = false
                    }
                }
                audioTrack?.seekTime = trimSec
                videoTrack?.seekTime = trimSec
                audioTrack?.isLoopModel = false
                videoTrack?.isLoopModel = false
                return
            }
            delegate?.sourceDidFinished()
            capacityQueue.async { [weak self] in
                self?.stopCapacityTimerOnCapacityQueue(invalidate: false)
            }
            if options.isLoopPlay {
                withClockState { $0.isAudioStalled = audioTrack == nil; if audioTrack == nil { $0.audioUnderrunFrozen = false; $0.acceptsAudio = false } }
                audioTrack?.isLoopModel = false
                videoTrack?.isLoopModel = false
                if state == .finished {
                    seek(time: 0) { _ in }
                }
            }
        }
    }

    private func adaptableVideo(loadingState: LoadingState) {
        if options.videoDisable || videoAdaptation == nil || loadingState.isEndOfFile || loadingState.isSeek || state == .seeking {
            return
        }
        guard let track = videoTrack else {
            return
        }
        videoAdaptation?.loadedCount = track.packetCount + track.frameCount
        videoAdaptation?.currentPlaybackTime = currentPlaybackTime
        videoAdaptation?.isPlayable = loadingState.isPlayable
        guard let (oldBitRate, newBitrate) = options.adaptable(state: videoAdaptation), oldBitRate != newBitrate,
              let newFFmpegAssetTrack = assetTracks.first(where: { $0.mediaType == .video && $0.bitRate == newBitrate })
        else {
            return
        }
        assetTracks.first { $0.mediaType == .video && $0.bitRate == oldBitRate }?.isEnabled = false
        newFFmpegAssetTrack.isEnabled = true
        lifecycleLock.lock()
        tracksDiscardDirty = true
        lifecycleLock.unlock()
        findBestAudio(videoTrack: newFFmpegAssetTrack)
        let bitRateState = VideoAdaptationState.BitRateState(bitRate: newBitrate, time: CACurrentMediaTime())
        videoAdaptation?.bitRateStates.append(bitRateState)
        delegate?.sourceDidChange(oldBitRate: oldBitRate, newBitrate: newBitrate)
    }

    private func findBestAudio(videoTrack: FFmpegAssetTrack) {
        guard videoAdaptation != nil, let first = assetTracks.first(where: { $0.mediaType == .audio && $0.isEnabled }) else {
            return
        }
        let index = av_find_best_stream(formatCtx, AVMEDIA_TYPE_AUDIO, -1, videoTrack.trackID, nil, 0)
        if index != first.trackID {
            first.isEnabled = false
            assetTracks.first { $0.mediaType == .audio && $0.trackID == index }?.isEnabled = true
            lifecycleLock.lock()
            tracksDiscardDirty = true
            lifecycleLock.unlock()
        }
    }
}

extension MEPlayerItem: OutputRenderSourceDelegate {
    func setPlaybackRate(_ rate: Double) {
        lifecycleLock.lock()
        isPlaybackActive = rate > 0
        lifecycleLock.unlock()
        withClockState { $0.videoClock.setRate(rate); $0.audioClock.setRate(rate) }
        updateCapacityTimerState()
    }

    func mainClock() -> KSClock {
        clockLock.withLock { $0.isAudioStalled ? $0.videoClock : $0.audioClock }
    }

    public func setVideo(time: CMTime, position: Int64) {
        lifecycleLock.lock()
        guard [.reading, .paused, .finished].contains(sourceState) else {
            lifecycleLock.unlock()
            return
        }
        let last = withClockState { state -> TimeInterval in
            state.videoClock.time = time
            state.videoClock.position = position
            return state.videoClock.lastMediaTime
        }
        let isFirstDisplayedFrame = !hasDisplayedFirstFrame
        hasDisplayedFirstFrame = true
        videoDisplayCount &+= 1
        let diff = last - lastVideoDisplayTime
        if diff > 1 {
            dynamicInfo.displayFPS = Double(videoDisplayCount) / diff
            videoDisplayCount = 0
            lastVideoDisplayTime = last
        }
        lifecycleLock.unlock()
        if isFirstDisplayedFrame { scheduleCapacityChange() }
    }

    public func markVideoDecoderForBackgroundRebuild() {
        lifecycleLock.lock()
        let track = videoTrack
        lifecycleLock.unlock()
        track?.markDecoderForReleaseOnFlush()
    }

    public func setAudio(time: CMTime, hostTime: TimeInterval, position: Int64) {
        clockLock.withLock { state in
            guard state.acceptsAudio, state.audioClock.rate > 0 else { return }
            state.audioClock.synchronize(time: time, hostTime: hostTime, force: false)
            state.audioClock.position = position
            if state.videoClock.rate > 0 {
                state.videoClock.synchronizeAnchor(to: state.audioClock.getTime(at: hostTime), hostTime: hostTime)
            }
            state.isAudioStalled = false
            state.audioUnderrunFrozen = false
            state.audioClock.isFrozen = false
        }
    }

    public func setAudioUnderrun(_ underrun: Bool) {
        clockLock.withLock { state in
            guard state.acceptsAudio, !state.isAudioStalled else { return }
            if underrun {
                state.audioUnderruns &+= 1
                let now = CACurrentMediaTime()
                state.audioClock.freeze(at: now)
                state.audioUnderrunFrozen = true
            } else {
                if state.audioClock.isFrozen {
                    state.audioClock.unfreeze(at: CACurrentMediaTime())
                }
                state.audioUnderrunFrozen = false
            }
        }
    }

    public func videoClockAnchor() -> VideoClockAnchor {
        let now = CACurrentMediaTime()
        let start = startTime
        let delay = options.videoDelay
        return clockLock.withLock { state in
            let clock = state.isAudioStalled ? state.videoClock : state.audioClock
            let rawTime = clock.getTime(at: now)
            let zeroTime = rawTime.isFinite ? rawTime - start.seconds - delay : (clock.time - start).seconds - delay
            return VideoClockAnchor(
                time: zeroTime,
                hostTime: now,
                rate: clock.rate,
                isFrozen: clock.isFrozen,
                startTime: start
            )
        }
    }

    public func updateVideoSyncDiff(_ diff: TimeInterval) {
        if diff.isFinite {
            dynamicInfo.audioVideoSyncDiff = diff
        }
    }

    public func dequeueTimedVideoFrame(upTo: TimeInterval, dropBefore: TimeInterval) -> VideoVTBFrame? {
        lifecycleLock.lock()
        guard [.reading, .paused, .finished].contains(sourceState), let videoTrack else {
            lifecycleLock.unlock()
            return nil
        }
        let startSec = startTime.seconds
        lifecycleLock.unlock()

        let upToAbs = upTo + startSec
        let dropBeforeAbs = dropBefore + startSec

        if let first = videoTrack.outputRenderQueue.peekFirst(),
           let last = videoTrack.outputRenderQueue.peekLast(),
           first.seconds < dropBeforeAbs - 0.5,
           last.seconds < dropBeforeAbs - 0.5 {
            guard let frame = videoTrack.getOutputRender(where: nil) else { return nil }
            dynamicInfo.submittedPictures += 1
            if videoTrack.frameCount == 0 { scheduleCapacityChange() }
            return frame
        }

        var selected: VideoVTBFrame?
        while let frame = videoTrack.getOutputRender(where: { candidate, _ in
            candidate.seconds <= upToAbs
        }) {
            if frame.seconds < dropBeforeAbs,
               let next = videoTrack.outputRenderQueue.peekFirst(),
               next.seconds <= upToAbs,
               next.seconds >= frame.seconds - 0.05 {
                dynamicInfo.droppedVideoFrameCount += 1
                continue
            }
            selected = frame
            break
        }

        if let selected,
           dropBeforeAbs - selected.seconds > 0.75,
           let asyncTrack = videoTrack as? AsyncPlayerItemTrack,
           asyncTrack.packetQueue.contains(where: { $0.isKeyFrame && $0.seconds > selected.seconds }) {
            while let packet = asyncTrack.packetQueue.pop(where: { item, _ in !item.isKeyFrame && item.seconds < dropBeforeAbs }) {
                dynamicInfo.droppedVideoPacketCount += 1
                _ = packet
            }
        }
        if selected != nil {
            dynamicInfo.submittedPictures += 1
            if videoTrack.frameCount == 0 { scheduleCapacityChange() }
        }
        return selected
    }

    public func getVideoOutputRender(force: Bool, targetTimestamp: TimeInterval, displayDuration: TimeInterval) -> VideoVTBFrame? {
        guard [.reading, .paused, .finished].contains(state), let videoTrack else { return nil }
        if force {
            guard let frame = videoTrack.getOutputRender(where: nil) else { return nil }
            dynamicInfo.audioVideoSyncDiff = frame.seconds - mainClock().getTime(at: targetTimestamp) + options.videoDelay
            dynamicInfo.submittedPictures += 1
            return frame
        }
        let clock = mainClock()
        let desired = clock.getTime(at: targetTimestamp) - options.videoDelay
        let leadWindow = min(0.5 / Double(max(videoTrack.fps, 1)), 0.5 * displayDuration * max(clock.rate, 1.0))
        var selected: VideoVTBFrame?
        if let next = videoTrack.outputRenderQueue.peekFirst() {
            dynamicInfo.audioVideoSyncDiff = next.seconds - desired
        } else {
            dynamicInfo.audioVideoSyncDiff = 0
        }
        while let next = videoTrack.getOutputRender(where: { frame, _ in frame.seconds <= desired + leadWindow }) {
            if selected != nil { dynamicInfo.droppedVideoFrameCount += 1 }
            selected = next
            dynamicInfo.audioVideoSyncDiff = next.seconds - desired
        }
        if let selected,
           desired - selected.seconds > 0.75,
           let asyncTrack = videoTrack as? AsyncPlayerItemTrack,
           asyncTrack.packetQueue.contains(where: { $0.isKeyFrame && $0.seconds > selected.seconds }) {
            while let packet = asyncTrack.packetQueue.pop(where: { item, _ in !item.isKeyFrame && item.seconds < desired }) {
                dynamicInfo.droppedVideoPacketCount += 1
                _ = packet
            }
        }
        if selected != nil { dynamicInfo.submittedPictures += 1 }
        if selected != nil, videoTrack.frameCount == 0 { scheduleCapacityChange() }
        return selected
    }

    public func getAudioOutputRender() -> AudioFrame? {
        let track = audioReadLock.withLock { state -> SyncPlayerItemTrack<AudioFrame>? in
            state.isReadable ? state.track : nil
        }
        return track?.getOutputRender(where: nil)
    }
}

extension AbstractAVIOContext {
    func getContext() -> UnsafeMutablePointer<AVIOContext> {
        // 需要持有ioContext，不然会被释放掉,等到shutdown在清空
        avio_alloc_context(av_malloc(Int(bufferSize)), bufferSize, writable ? 1 : 0, Unmanaged.passRetained(self).toOpaque()) { opaque, buffer, size -> Int32 in
            let value = Unmanaged<AbstractAVIOContext>.fromOpaque(opaque!).takeUnretainedValue()
            let ret = value.read(buffer: buffer, size: size)
            return Int32(ret)
        } _: { opaque, buffer, size -> Int32 in
            let value = Unmanaged<AbstractAVIOContext>.fromOpaque(opaque!).takeUnretainedValue()
            let ret = value.write(buffer: buffer, size: size)
            return Int32(ret)
        } _: { opaque, offset, whence -> Int64 in
            let value = Unmanaged<AbstractAVIOContext>.fromOpaque(opaque!).takeUnretainedValue()
            if whence == AVSEEK_SIZE {
                return value.fileSize()
            }
            return value.seek(offset: offset, whence: whence)
        }
    }
}
