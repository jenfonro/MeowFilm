//
//  KSMEPlayer.swift
//  KSPlayer
//
//  Created by kintan on 2018/3/9.
//

import AVFoundation
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

public class KSMEPlayer: NSObject {
    private var loopCount = 1
    private let playerItem: MEPlayerItem
    public let audioOutput: AudioOutput
    private let options: KSOptions
    private var isShutdown = false
    private var hasFailed = false
    private var seekGeneration = UUID()
    private var backgroundAudioOnlyRequested: Bool
    private var foregroundResyncInProgress = false
    private var pendingAudioStartCount = 0
    private var pendingAudioFormat: AVAudioFormat?
    private var isAudioOutputPrepared = false
    public private(set) var videoOutput: (VideoOutput & UIView)? {
        didSet {
            oldValue?.invalidate()
            runOnMainThread {
                oldValue?.removeFromSuperview()
            }
        }
    }

    public private(set) var bufferingProgress = 0 {
        willSet {
            runOnMainThread { [weak self] in
                guard let self else { return }
                delegate?.changeBuffering(player: self, progress: newValue)
            }
        }
    }

    public private(set) var playableTime = TimeInterval(0)
    public var onPlayableTimeChanged: ((TimeInterval) -> Void)?
    private var lastPublishedPlayableTime: TimeInterval?
    public weak var delegate: MediaPlayerDelegate?
    /// The product PiP owner rebinds when the native output replaces its layer.
    public var onDisplayLayerChanged: ((AVSampleBufferDisplayLayer) -> Void)?
    public private(set) var isReadyToPlay = false

    public var playbackRate: Float = 1 {
        didSet {
            if playbackRate != audioOutput.playbackRate {
                audioOutput.playbackRate = playbackRate
                if audioOutput is AudioUnitPlayer {
                    var audioFilters = options.audioFilters.filter {
                        !$0.hasPrefix("atempo=")
                    }
                    if playbackRate != 1 {
                        audioFilters.append("atempo=\(playbackRate)")
                    }
                    options.audioFilters = audioFilters
                }
            }
            videoOutput?.playbackRate = playbackRate
            if pendingAudioStartCount == 0 {
                playerItem.setPlaybackRate(isPlaying && loadState == .playable && !isShutdown && !hasFailed
                                           ? Double(playbackRate) : 0)
            }
        }
    }

    public private(set) var loadState = MediaLoadState.idle {
        didSet {
            if loadState != oldValue {
                playOrPause()
            }
        }
    }

    public private(set) var playbackState = MediaPlaybackState.idle {
        didSet {
            if playbackState != oldValue {
                playOrPause()
                if playbackState == .finished {
                    runOnMainThread { [weak self] in
                        guard let self else { return }
                        delegate?.finish(player: self, error: nil)
                    }
                }
            }
        }
    }

    public required init(url: URL, options: KSOptions) {
        audioOutput = KSOptions.audioPlayerType.init()
        playerItem = MEPlayerItem(url: url, options: options)
        if options.videoDisable {
            videoOutput = nil
        } else {
            videoOutput = KSOptions.videoPlayerType.init(options: options)
        }
        self.options = options
        backgroundAudioOnlyRequested = options.startWithVideoDecodingPaused
        super.init()
        playerItem.delegate = self
        playerItem.onAudioSwitchFallbackSeek = { [weak self] in
            DispatchQueue.main.async { self?.videoOutput?.flush(removingImage: false) }
        }
        audioOutput.onFailure = { [weak self] error in
            self?.playerItem.codecDidFail(error: error)
        }
        audioOutput.renderSource = playerItem
        videoOutput?.renderSource = playerItem
        videoOutput?.displayLayerDelegate = self
        #if !os(macOS)
        NotificationCenter.default.addObserver(self, selector: #selector(audioRouteChange), name: AVAudioSession.routeChangeNotification, object: AVAudioSession.sharedInstance())
        if #available(tvOS 15.0, iOS 15.0, *) {
            NotificationCenter.default.addObserver(self, selector: #selector(spatialCapabilityChange), name: AVAudioSession.spatialPlaybackCapabilitiesChangedNotification, object: nil)
        }
        #endif
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        videoOutput?.invalidate()
        playerItem.shutdown()
    }
}

// MARK: - private functions

private extension KSMEPlayer {
    func playOrPause() {
        runOnMainThread { [weak self] in
            guard let self, !self.isShutdown, !self.hasFailed else { return }
            let isPaused = !(self.playbackState == .playing && self.loadState == .playable && !self.foregroundResyncInProgress)
            if isPaused {
                self.audioOutput.pause()
                self.playerItem.setPlaybackRate(0)
                self.videoOutput?.pause()
            } else if !self.playerItem.hasAudioTrack {
                self.playerItem.setPlaybackRate(Double(self.playbackRate))
                self.videoOutput?.play()
                self.delegate?.changeLoadState(player: self)
            } else {
                self.preparePendingAudioOutputIfNeeded()
                self.pendingAudioStartCount += 1
                self.audioOutput.startPlayback { [weak self] started in
                    runOnMainThread {
                        guard let self else { return }
                        self.pendingAudioStartCount -= 1
                        guard started, self.pendingAudioStartCount == 0, self.playbackState == .playing,
                              self.loadState == .playable, !self.isShutdown, !self.hasFailed,
                              !self.foregroundResyncInProgress else { return }
                        self.playerItem.setPlaybackRate(Double(self.playbackRate))
                        self.videoOutput?.play()
                        self.delegate?.changeLoadState(player: self)
                    }
                }
            }
            if self.playerItem.hasAudioTrack { self.delegate?.changeLoadState(player: self) }
        }
    }

    private func preparePendingAudioOutputIfNeeded() {
        guard !isAudioOutputPrepared else { return }
        let format = tracks(mediaType: .audio).first { $0.isEnabled }.flatMap {
            $0 as? FFmpegAssetTrack
        }?.audioDescriptor?.audioFormat ?? pendingAudioFormat
        guard let format else { return }
        pendingAudioFormat = nil
        isAudioOutputPrepared = true
        KSLog("[audio] audio type: \(audioOutput) prepare audioFormat )")
        audioOutput.prepare(audioFormat: format)
    }

    @objc private func spatialCapabilityChange(notification _: Notification) {
        KSLog("[audio] spatialCapabilityChange")
        for track in tracks(mediaType: .audio) {
            (track as? FFmpegAssetTrack)?.audioDescriptor?.updateAudioFormat()
        }
    }

    #if !os(macOS)
    @objc private func audioRouteChange(notification: Notification) {
        KSLog("[audio] audioRouteChange")
        guard let reason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt else {
            return
        }
//        let routeChangeReason = AVAudioSession.RouteChangeReason(rawValue: reason)
//        guard [AVAudioSession.RouteChangeReason.newDeviceAvailable, .oldDeviceUnavailable, .routeConfigurationChange].contains(routeChangeReason) else {
//            return
//        }
        for track in tracks(mediaType: .audio) {
            (track as? FFmpegAssetTrack)?.audioDescriptor?.updateAudioFormat()
        }
        audioOutput.flush()
    }
    #endif
}

extension KSMEPlayer: MEPlayerDelegate {
    func sourceDidOpened() {
        options.readyTime = CACurrentMediaTime()
        let vidoeTracks = tracks(mediaType: .video)
        if vidoeTracks.isEmpty {
            sourceDidFailed(error: NSError(domain: KSPlayerErrorDomain,
                                           code: KSPlayerErrorCode.videoTracksUnplayable.rawValue))
            return
        }
        let audioDescriptor = tracks(mediaType: .audio).first { $0.isEnabled }.flatMap {
            $0 as? FFmpegAssetTrack
        }?.audioDescriptor
        runOnMainThread { [weak self] in
            guard let self, !self.isShutdown, !self.hasFailed else { return }
            isReadyToPlay = true
            pendingAudioFormat = audioDescriptor?.audioFormat
            isAudioOutputPrepared = false
            (videoOutput as? MetalPlayView)?.videoRotationDegrees = playerItem.videoRotationDegrees
            if let controlTimebase = videoOutput?.displayLayer.controlTimebase,
               options.startPlayTime.isFinite, options.startPlayTime >= 0 {
                CMTimebaseSetTime(controlTimebase, time: CMTime(seconds: options.startPlayTime, preferredTimescale: 600))
            }
            delegate?.readyToPlay(player: self)
        }
    }

    func sourceDidFailed(error: NSError?) {
        runOnMainThread { [weak self] in
            guard let self, !self.isShutdown, !self.hasFailed else { return }
            self.hasFailed = true
            self.playerItem.setPlaybackRate(0)
            self.playbackState = .stopped
            self.loadState = .idle
            self.isReadyToPlay = false
            self.audioOutput.pause()
            self.videoOutput?.pause()
            self.videoOutput?.fail()
            self.delegate?.finish(player: self, error: error)
        }
    }

    func sourceDidFinished() {
        runOnMainThread { [weak self] in
            guard let self, !self.isShutdown, !self.hasFailed else { return }
            if !self.options.isLoopPlay { self.videoOutput?.finish() }
            if self.options.isLoopPlay {
                self.loopCount += 1
                self.delegate?.playBack(player: self, loopCount: self.loopCount)
                self.preparePendingAudioOutputIfNeeded()
                self.audioOutput.startPlayback { [weak self] started in
                    DispatchQueue.main.async {
                        guard let self, started, !self.isShutdown, !self.hasFailed else { return }
                        self.playerItem.setPlaybackRate(Double(self.playbackRate))
                        self.videoOutput?.play()
                    }
                }
            } else {
                self.playbackState = .finished
            }
        }
    }

    public var bufferedPacketBytes: Int64 { playerItem.bufferedPacketBytes }

    public func updateBufferLimits(maxDuration: TimeInterval, maxBytes: Int64) {
        playerItem.updateBufferLimits(maxDuration: maxDuration, maxBytes: maxBytes)
    }

    @MainActor
    public func restorePausedFrameIfNeeded() {
        (videoOutput as? MetalPlayView)?.restorePausedFrameIfNeeded()
    }

    func sourceDidChange(loadingState: LoadingState) {
        guard !isShutdown, !hasFailed else { return }
        playableTime = duration > 0
            ? min(duration, max(currentPlaybackTime, playerItem.bufferedEndTime))
            : currentPlaybackTime
        let reachedDuration = duration > 0 && playableTime >= duration && lastPublishedPlayableTime.map { $0 < duration } != false
        if (lastPublishedPlayableTime.map { abs(playableTime - $0) >= 0.25 } ?? true) || reachedDuration {
            lastPublishedPlayableTime = playableTime
            let nextPlayableTime = playableTime
            runOnMainThread { [weak self] in self?.onPlayableTimeChanged?(nextPlayableTime) }
        }
        if loadState == .playable {
            if !loadingState.isEndOfFile, loadingState.frameCount == 0, loadingState.packetCount == 0, options.preferredForwardBufferDuration != 0 {
                loadState = .loading
                if playbackState == .playing {
                    runOnMainThread { [weak self] in
                        // 在主线程更新进度
                        self?.bufferingProgress = 0
                    }
                }
            }
        } else {
            if loadingState.isFirst {
                if videoOutput?.pixelBuffer == nil {
                    runOnMainThread { [weak self] in
                        guard let self, !self.isShutdown else { return }
                        self.videoOutput?.readNextFrame()
                    }
                }
            }
            var progress = 100
            if loadingState.isPlayable {
                loadState = .playable
            } else {
                if loadingState.progress.isInfinite {
                    progress = 100
                } else if loadingState.progress.isNaN {
                    progress = 0
                } else {
                    progress = min(100, Int(loadingState.progress))
                }
            }
            if playbackState == .playing {
                runOnMainThread { [weak self] in
                    // 在主线程更新进度
                    self?.bufferingProgress = progress
                }
            }
        }
        if duration == 0, playbackState == .playing, loadState == .playable {
            if let rate = options.liveAdaptivePlaybackRate(loadingState: loadingState) {
                playbackRate = rate
            }
        }
    }

    func sourceDidChange(oldBitRate: Int64, newBitrate: Int64) {
        KSLog("oldBitRate \(oldBitRate) change to newBitrate \(newBitrate)")
    }
}

extension KSMEPlayer: MediaPlayerProtocol {
    public var chapters: [Chapter] {
        playerItem.chapters
    }

    public var subtitleDataSouce: SubtitleDataSouce? { self }
    public var playbackVolume: Float {
        get {
            audioOutput.volume
        }
        set {
            audioOutput.volume = newValue
        }
    }

    public var isPlaying: Bool { playbackState == .playing }

    @MainActor
    public var naturalSize: CGSize {
        options.display == .plane ? playerItem.naturalSize : KSOptions.sceneSize
    }

    public var view: UIView? { videoOutput }

    public var currentPlaybackTime: TimeInterval {
        get {
            playerItem.currentPlaybackTime
        }
        set {
            seek(time: newValue) { _ in }
        }
    }

    /// 定时显示层路径直接读取零基 `controlTimebase`，其余路径回退 `MEPlayerItem.displayedVideoTime`。
    public var displayedVideoTime: TimeInterval {
        if options.isUseDisplayLayer(),
           (videoOutput as? MetalPlayView)?.isUsingDisplayLayerForPresentation ?? true,
           let controlTimebase = videoOutput?.displayLayer.controlTimebase {
            let seconds = CMTimeGetSeconds(CMTimebaseGetTime(controlTimebase))
            if seconds.isFinite {
                return max(0, seconds)
            }
        }
        return playerItem.displayedVideoTime
    }

    public var duration: TimeInterval { playerItem.duration }

    public var fileSize: Double { playerItem.fileSize }

    public var seekable: Bool { playerItem.seekable }

    public var dynamicInfo: DynamicInfo? {
        playerItem.dynamicInfo
    }

    @MainActor
    public func setVideoOutputPaused(_ paused: Bool) {
        backgroundAudioOnlyRequested = paused
        if paused {
            foregroundResyncInProgress = false
            videoOutput?.setVideoOutputPaused(true)
            playerItem.setVideoDecodingPaused(true)
            playOrPause()
        } else {
            playerItem.setVideoDecodingPaused(false)
            videoOutput?.setVideoOutputPaused(false)
        }
    }

    @MainActor
    public func waitForFirstAudioReady(timeout: Duration = .seconds(15)) async throws {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while true {
            try Task.checkCancellation()
            guard !isShutdown, backgroundAudioOnlyRequested else { throw FrameOutputError.cancelled }
            guard !hasFailed, playerItem.hasAudioTrack else { throw FrameOutputError.failed }
            if playerItem.hasPlayableAudioFrame {
                playerItem.codecDidChangeCapacity()
                return
            }
            if playerItem.isAudioTrackExhausted || playbackState == .finished { throw FrameOutputError.finished }
            guard ContinuousClock.now < deadline else { throw FrameOutputError.timedOut }
            try await Task.sleep(for: .milliseconds(16))
        }
    }

    @MainActor
    public func resyncVideoForForeground() async {
        backgroundAudioOnlyRequested = false
        guard !isShutdown, !hasFailed, isReadyToPlay else {
            setVideoOutputPaused(false)
            return
        }
        videoOutput?.recoverDisplayLayerIfNeeded()
        if seekable {
            let generation = UUID()
            seekGeneration = generation
            let target = max(0, currentPlaybackTime)
            foregroundResyncInProgress = true
            audioOutput.pause()
            let result = await withCheckedContinuation { continuation in
                playerItem.seek(time: target, resumeVideoDecoding: true) { continuation.resume(returning: $0) }
            }
            guard generation == seekGeneration, !isShutdown, !hasFailed, !backgroundAudioOnlyRequested else { return }
            foregroundResyncInProgress = false
            if result {
                videoOutput?.setVideoOutputPaused(false)
                videoOutput?.flush(removingImage: false)
                audioOutput.flush()
                if let controlTimebase = videoOutput?.displayLayer.controlTimebase {
                    CMTimebaseSetTime(controlTimebase, time: CMTime(seconds: target, preferredTimescale: 600))
                }
            } else {
                playerItem.resumeReadingAfterFailedForegroundResync()
                videoOutput?.setVideoOutputPaused(false)
            }
        } else {
            setVideoOutputPaused(false)
        }
        playOrPause()
        if playbackState == .paused {
            await videoOutput?.waitAndRenderSeekFrame(timeout: .seconds(5))
        }
    }

    public func seek(time: TimeInterval, completion: @escaping ((Bool) -> Void)) {
        seek(time: time, resumeVideoDecoding: false, completion: completion)
    }

    public func seek(time: TimeInterval, resumeVideoDecoding: Bool, completion: @escaping ((Bool) -> Void)) {
        guard !isShutdown, !hasFailed, time.isFinite else {
            runOnMainThread { completion(false) }
            return
        }
        let generation = UUID()
        seekGeneration = generation
        foregroundResyncInProgress = false
        if resumeVideoDecoding { backgroundAudioOnlyRequested = false }
        let time = max(time, 0)
        playbackState = .seeking
        if time > playerItem.bufferedEndTime {
            runOnMainThread { [weak self] in
                self?.bufferingProgress = 0
            }
        }
        let seekTime: TimeInterval
        if time >= duration, options.isLoopPlay {
            seekTime = 0
        } else {
            seekTime = time
        }
        audioOutput.flush()
        videoOutput?.flush(removingImage: false)
        playerItem.seek(time: seekTime, resumeVideoDecoding: resumeVideoDecoding) { [weak self] result in
            guard let self, generation == self.seekGeneration else {
                completion(false)
                return
            }
            if resumeVideoDecoding, !self.backgroundAudioOnlyRequested {
                if !result { self.playerItem.resumeReadingAfterFailedForegroundResync() }
                MainActor.assumeIsolated {
                    self.videoOutput?.recoverDisplayLayerIfNeeded()
                    self.videoOutput?.setVideoOutputPaused(false)
                }
            }
            // Decoder callbacks from before the seek cannot be a new witness.
            self.videoOutput?.flush(removingImage: false)
            if result {
                self.audioOutput.flush()
                runOnMainThread { [weak self] in
                    guard let self else { return }
                    if let controlTimebase = self.videoOutput?.displayLayer.controlTimebase {
                        CMTimebaseSetTime(controlTimebase, time: CMTime(seconds: seekTime, preferredTimescale: 600))
                    }
                }
            }
            completion(result)
        }
    }

    /// Interrupts this item's pending native seek, without closing the session.
    /// Its original completion runs only after the native operation exits.
    public func markVideoDecoderForBackgroundRebuild() {
        playerItem.markVideoDecoderForBackgroundRebuild()
    }

    public func cancelSeek() {
        seekGeneration = UUID()
        playerItem.cancelSeek()
        videoOutput?.flush(removingImage: false)
    }

    public func prepareToPlay() {
        guard !isShutdown else { return }
        KSLog("prepareToPlay \(self)")
        options.prepareTime = CACurrentMediaTime()
        playerItem.prepareToPlay()
        bufferingProgress = 0
    }

    public func play() {
        guard !isShutdown, !hasFailed else { return }
        KSLog("play \(self)")
        playbackState = .playing
    }

    public func pause() {
        KSLog("pause \(self)")
        playbackState = .paused
    }

    public func shutdown() {
        isShutdown = true
        audioOutput.pause()
        playerItem.setPlaybackRate(0)
        videoOutput?.pause()
        KSLog("shutdown \(self)")
        playbackState = .stopped
        loadState = .idle
        isReadyToPlay = false
        pendingAudioFormat = nil
        isAudioOutputPrepared = false
        loopCount = 0
        playerItem.shutdown()
        options.prepareTime = 0
        options.dnsStartTime = 0
        options.tcpStartTime = 0
        options.tcpConnectedTime = 0
        options.openTime = 0
        options.findTime = 0
        options.readyTime = 0
        options.readAudioTime = 0
        options.readVideoTime = 0
        options.decodeAudioTime = 0
        options.decodeVideoTime = 0
        videoOutput?.flush(removingImage: true)
    }

    /// Terminal close. No input, decoder, native audio or display-link work
    /// remains when this returns. `shutdown()` alone is not a drain signal.
    @MainActor
    public func shutdownAndWait() async {
        shutdown()
        let item = playerItem
        let output = audioOutput
        let video = videoOutput
        video?.invalidate()
        video?.renderSource = nil
        await withCheckedContinuation { continuation in
            let pending = DispatchGroup()
            pending.enter()
            item.shutdown { pending.leave() }
            pending.enter()
            output.shutdown { pending.leave() }
            pending.notify(queue: .main) {
                video?.flush(removingImage: true)
                continuation.resume()
            }
        }
    }

    /// Renders the destination frame after a paused-state seek without
    /// starting audio or resuming playback.
    @MainActor
    public func presentCurrentFrameIfPaused(timeout: Duration = .seconds(5)) async {
        await videoOutput?.waitAndRenderSeekFrame(timeout: timeout)
    }

    /// Prepares only picture. It neither starts the playback clock nor audio.
    @MainActor
    public func waitForFirstVideoFrame() async throws {
        guard !isShutdown else { throw FrameOutputError.cancelled }
        guard let videoOutput else { throw FrameOutputError.failed }
        try await videoOutput.waitForFirstFrame()
        guard !isShutdown else { throw FrameOutputError.cancelled }
        // The timer's last capacity snapshot may predate this seek's frames.
        // Reevaluate actual queues before the caller applies its playback intent.
        playerItem.codecDidChangeCapacity()
    }

    /// Cancels only waits that have already started, not future picture output.
    @MainActor
    public func cancelPendingFrame() {
        videoOutput?.cancelPendingFrame()
    }

    @MainActor
    public var contentMode: ContentMode {
        get {
            view?.contentMode ?? .center
        }
        set {
            view?.contentMode = newValue
        }
    }

    public func thumbnailImageAtCurrentTime() async -> CGImage? {
        videoOutput?.pixelBuffer?.cgImage()
    }

    public var isMuted: Bool {
        get {
            audioOutput.isMuted
        }
        set {
            audioOutput.isMuted = newValue
        }
    }

    public func tracks(mediaType: AVFoundation.AVMediaType) -> [MediaPlayerTrack] {
        playerItem.assetTracks.compactMap { track -> MediaPlayerTrack? in
            if track.mediaType == mediaType {
                return track
            } else if mediaType == .subtitle {
                return track.closedCaptionsTrack
            }
            return nil
        }
    }

    public func select(track: some MediaPlayerTrack) {
        guard !isShutdown else { return }
        let result = playerItem.select(track: track) { [weak self] format in
            guard let self else { return }
            self.audioOutput.flush()
            if let format {
                if self.isAudioOutputPrepared {
                    self.audioOutput.prepare(audioFormat: format)
                } else {
                    self.pendingAudioFormat = format
                }
            }
        }
        switch result {
        case .ignored, .audioSeamless:
            break
        case .fullSeek(let videoChanged):
            audioOutput.flush()
            if track.mediaType == .audio, let assetTrack = track as? FFmpegAssetTrack,
               let format = assetTrack.audioDescriptor?.audioFormat {
                if isAudioOutputPrepared {
                    audioOutput.prepare(audioFormat: format)
                } else {
                    pendingAudioFormat = format
                }
            }
            if videoChanged {
                runOnMainThread { [weak self] in
                    guard let self else { return }
                    (self.videoOutput as? MetalPlayView)?.videoRotationDegrees = self.playerItem.videoRotationDegrees
                }
            }
            videoOutput?.flush(removingImage: false)
            if videoChanged && playbackState == .paused && !backgroundAudioOnlyRequested {
                Task { @MainActor [weak self] in
                    await self?.videoOutput?.waitAndRenderSeekFrame(timeout: .seconds(5))
                }
            }
        }
    }
}

extension KSMEPlayer: DisplayLayerDelegate {
    public func change(displayLayer: AVSampleBufferDisplayLayer) {
        onDisplayLayerChanged?(displayLayer)
    }
}

public extension KSMEPlayer {
    func startRecord(url: URL) {
        playerItem.startRecord(url: url)
    }

    func stoptRecord() {
        playerItem.stopRecord()
    }
}
