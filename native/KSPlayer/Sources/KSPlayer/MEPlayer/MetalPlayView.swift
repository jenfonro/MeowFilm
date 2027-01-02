//
//  MetalPlayView.swift
//  KSPlayer
//
//  Created by kintan on 2018/3/11.
//

import AVFoundation
import Combine
import CoreMedia
#if os(iOS)
import UIKit
#endif
import IOSurface
#if canImport(MetalKit)
import MetalKit
#endif
public protocol DisplayLayerDelegate: NSObjectProtocol {
    func change(displayLayer: AVSampleBufferDisplayLayer)
}

public protocol VideoOutput: FrameOutput {
    var displayLayerDelegate: DisplayLayerDelegate? { get set }
    var options: KSOptions { get set }
    var displayLayer: AVSampleBufferDisplayLayer { get }
    var pixelBuffer: PixelBufferProtocol? { get }
    var playbackRate: Float { get set }
    init(options: KSOptions)
    func invalidate()
    func fail()
    func finish()
    func readNextFrame()
    func flush(removingImage: Bool)
    @MainActor func setVideoOutputPaused(_ paused: Bool)
    @MainActor func recoverDisplayLayerIfNeeded()
    @MainActor func cancelPendingFrame()
    @MainActor func waitForFirstFrame() async throws
    @MainActor func waitAndRenderSeekFrame(timeout: Duration) async
}

public enum FrameOutputError: Error {
    case cancelled
    case failed
    case finished
    case timedOut
    case presentationUnavailable
}

private enum SampleBufferEnqueueResult {
    case enqueued
    case backpressure
    case failed
}

private final class VideoFrameFeeder: @unchecked Sendable {
    struct FeedState {
        var layerRef: AVSampleBufferDisplayLayer?
        var timebase: CMTimebase?
        var feedTimer: DispatchSourceTimer?
        var feedTimerInterval: TimeInterval = 0
        var isFeeding = false
        var playbackRate: Float = 1
        var fps: Float = 60
        var isDovi = false
        var formatDescription: CMVideoFormatDescription?
        var lastEnqueuedZeroPTS: Double?
        var lastEnqueuedZeroCMTime: CMTime?
        var lastWallEnqueueTime: TimeInterval = 0
        var lastEnqueuedPixelBuffer: PixelBufferProtocol?
        var lastTimebaseRate: Double?
        var usesMetalFallback = false
        var useDisplayLayer = true
        var isInvalidated = false
        var isSuspended = false
        weak var renderSource: OutputRenderSourceDelegate?
        var options: KSOptions
    }

    let queue = DispatchQueue(label: "ks.video.feed", qos: .userInteractive)
    private var state: FeedState
    weak var owner: MetalPlayView?

    init(options: KSOptions, useDisplayLayer: Bool) {
        state = FeedState(useDisplayLayer: useDisplayLayer, options: options)
    }

    deinit {
        state.feedTimer?.cancel()
        state.feedTimer = nil
    }

    func sync<T>(_ body: (inout FeedState) -> T) -> T {
        queue.sync {
            body(&state)
        }
    }

    func updatePlaybackRate(_ rate: Float) {
        queue.sync {
            state.playbackRate = rate
            if state.isFeeding, !state.usesMetalFallback, let timebase = state.timebase {
                if state.renderSource?.videoClockAnchor().isFrozen != true {
                    CMTimebaseSetRate(timebase, rate: Double(rate))
                    state.lastTimebaseRate = Double(rate)
                }
                updateFeedTimerIntervalOnQueue()
            }
        }
    }

    func startFeeding(useDisplayLayer: Bool, rate: Float, fallbackAnchor: CMTime?) {
        queue.sync {
            state.useDisplayLayer = useDisplayLayer
            state.playbackRate = rate
            if let timebase = state.timebase {
                let hostCMTime = CMClockGetTime(CMClockGetHostTimeClock())
                let clockAnchor = state.renderSource?.videoClockAnchor()
                let anchorCMTime: CMTime
                if let clockAnchor, clockAnchor.time.isFinite {
                    anchorCMTime = CMTime(seconds: clockAnchor.time, preferredTimescale: 600)
                } else if let fallbackAnchor, fallbackAnchor.isValid, fallbackAnchor.isNumeric {
                    anchorCMTime = fallbackAnchor
                } else {
                    anchorCMTime = CMTimebaseGetTime(timebase)
                }
                let effectiveRate = (clockAnchor?.isFrozen == true) ? 0.0 : Double(rate)
                try? timebase.setRateAndAnchorTime(rate: effectiveRate, anchorTime: anchorCMTime, referenceTime: hostCMTime)
                state.lastTimebaseRate = effectiveRate
            }
            state.isFeeding = true
            startFeedTimerOnQueue()
        }
    }

    func pauseFeeding() -> (pixelBuffer: PixelBufferProtocol?, zeroCMTime: CMTime?) {
        queue.sync {
            stopFeedTimerOnQueue()
            if let timebase = state.timebase {
                CMTimebaseSetRate(timebase, rate: 0)
            }
            state.lastTimebaseRate = 0
            return (state.lastEnqueuedPixelBuffer, state.lastEnqueuedZeroCMTime)
        }
    }

    func flushFeeding(removingImage: Bool) -> Bool {
        queue.sync {
            let wasFeeding = state.isFeeding
            stopFeedTimerOnQueue()
            state.lastEnqueuedZeroPTS = nil
            state.lastEnqueuedZeroCMTime = nil
            state.lastWallEnqueueTime = 0
            state.usesMetalFallback = false
            state.lastTimebaseRate = nil
            if removingImage {
                state.lastEnqueuedPixelBuffer = nil
            }
            return wasFeeding
        }
    }

    func invalidateFeeding() {
        queue.sync {
            state.isInvalidated = true
            stopFeedTimerOnQueue()
            state.layerRef = nil
            state.timebase = nil
            state.lastEnqueuedZeroPTS = nil
            state.lastEnqueuedZeroCMTime = nil
            state.lastWallEnqueueTime = 0
            state.lastEnqueuedPixelBuffer = nil
            state.renderSource = nil
        }
    }

    private func feedInterval(fps: Float, rate: Float) -> TimeInterval {
        min(0.025, max(0.012, 0.5 / max(Double(fps) * Double(rate), 1.0)))
    }

    private func startFeedTimerOnQueue() {
        let interval = feedInterval(fps: state.fps, rate: state.playbackRate)
        if let existing = state.feedTimer {
            if abs(state.feedTimerInterval - interval) > 0.001 {
                existing.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(2))
                state.feedTimerInterval = interval
            }
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            self?.feedTick()
        }
        state.feedTimer = timer
        state.feedTimerInterval = interval
        timer.resume()
    }

    private func updateFeedTimerIntervalOnQueue() {
        guard state.isFeeding, let timer = state.feedTimer else { return }
        let interval = feedInterval(fps: state.fps, rate: state.playbackRate)
        if abs(state.feedTimerInterval - interval) > 0.001 {
            timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(2))
            state.feedTimerInterval = interval
        }
    }

    private func stopFeedTimerOnQueue() {
        state.feedTimer?.cancel()
        state.feedTimer = nil
        state.feedTimerInterval = 0
        state.isFeeding = false
    }

    static func zeroBasedTime(for cmtime: CMTime, startTime: CMTime) -> CMTime {
        guard cmtime.isValid, cmtime.isNumeric else { return .zero }
        guard startTime.isValid, startTime.isNumeric, startTime != .zero else { return cmtime }
        let subtracted = CMTimeSubtract(cmtime, startTime)
        return subtracted.isValid && subtracted.isNumeric ? subtracted : cmtime
    }

    static func sampleDuration(for frame: VideoVTBFrame) -> CMTime {
        if frame.duration > 0, frame.timebase.num > 0, frame.timebase.den > 0 {
            let dur = frame.timebase.cmtime(for: frame.duration)
            if dur.isValid, dur.isNumeric, dur.seconds > 0, dur.seconds <= 10.0 {
                return dur
            }
        }
        return CMTime(seconds: 1.0 / max(Double(frame.fps), 1.0), preferredTimescale: 600)
    }

    private func feedTick() {
        guard !state.isInvalidated,
              !state.isSuspended,
              state.isFeeding,
              !state.usesMetalFallback,
              let layerRef = state.layerRef,
              let timebase = state.timebase,
              let renderSource = state.renderSource else {
            return
        }

        let needsRecovery: Bool
        if #available(macOS 11.0, iOS 14, tvOS 14, *) {
            needsRecovery = layerRef.status == .failed || layerRef.requiresFlushToResumeDecoding
        } else {
            needsRecovery = layerRef.status == .failed
        }
        if needsRecovery {
            DispatchQueue.main.async { [weak owner = self.owner] in
                MainActor.assumeIsolated {
                    guard let owner, !owner.isInvalidatedOnMain else { return }
                    owner.recoverDisplayLayerIfNeeded()
                }
            }
            return
        }

        let anchor = renderSource.videoClockAnchor()
        let hostCMTime = CMClockGetTime(CMClockGetHostTimeClock())
        let hostNow = CMTimeGetSeconds(hostCMTime)
        let clockTimeNow = anchor.isFrozen
            ? anchor.time
            : anchor.time + (hostNow - anchor.hostTime) * anchor.rate

        var timebaseNow = CMTimeGetSeconds(CMTimebaseGetTime(timebase))
        if !timebaseNow.isFinite {
            timebaseNow = clockTimeNow
        }

        if anchor.isFrozen || anchor.rate <= 0 {
            if state.lastTimebaseRate != 0 {
                CMTimebaseSetRate(timebase, rate: 0)
                state.lastTimebaseRate = 0
            }
            renderSource.updateVideoSyncDiff(timebaseNow - clockTimeNow)
            return
        }

        let nominalRate = Double(state.playbackRate)
        let drift = clockTimeNow - timebaseNow
        if abs(drift) >= 0.08 {
            let clockCMTime = CMTime(seconds: clockTimeNow, preferredTimescale: 600)
            try? timebase.setRateAndAnchorTime(rate: nominalRate, anchorTime: clockCMTime, referenceTime: hostCMTime)
            state.lastTimebaseRate = nominalRate
            timebaseNow = clockTimeNow
        } else if abs(drift) > 0.015 {
            let adjustment = min(0.02, max(-0.02, drift * 0.5))
            let adjustedRate = nominalRate * (1.0 + adjustment)
            if state.lastTimebaseRate.map({ abs($0 - adjustedRate) > 1e-4 }) ?? true {
                CMTimebaseSetRate(timebase, rate: adjustedRate)
                state.lastTimebaseRate = adjustedRate
            }
        } else {
            if state.lastTimebaseRate.map({ abs($0 - nominalRate) > 1e-4 }) ?? true {
                CMTimebaseSetRate(timebase, rate: nominalRate)
                state.lastTimebaseRate = nominalRate
            }
        }
        renderSource.updateVideoSyncDiff(timebaseNow - clockTimeNow)

        let fps = max(Double(state.fps), 1.0)
        let effectiveRate = max(Double(state.playbackRate), 1.0)
        let lookahead = min(0.16, max(0.08, 3.0 / fps)) * effectiveRate
        let lateThreshold = max(0.06, 1.5 / fps)
        let highRateDecimate = Double(state.fps) * Double(state.playbackRate) > 65.0
        let minMediaStep = Double(state.playbackRate) / 60.0

        var formatChanged = false
        var updatedFPS = state.fps
        var updatedIsDovi = state.isDovi
        var updatedFormatDescription = state.formatDescription

        while layerRef.isReadyForMoreMediaData {
            let upTo = timebaseNow + lookahead
            let dropBefore = timebaseNow - lateThreshold
            guard var frame = renderSource.dequeueTimedVideoFrame(upTo: upTo, dropBefore: dropBefore) else {
                break
            }
            guard let framePixelBuffer = frame.corePixelBuffer else {
                continue
            }
            if framePixelBuffer.cvPixelBuffer == nil || !state.useDisplayLayer {
                stopFeedTimerOnQueue()
                state.usesMetalFallback = true
                let handoffFrame = frame
                DispatchQueue.main.async { [weak owner = self.owner] in
                    MainActor.assumeIsolated {
                        owner?.handoffToMetalFallback(firstFrame: handoffFrame)
                    }
                }
                return
            }

            var zeroTime = Self.zeroBasedTime(for: frame.cmtime, startTime: anchor.startTime)
            var zeroPTS = zeroTime.seconds

            if highRateDecimate,
               let lastZero = state.lastEnqueuedZeroPTS,
               zeroPTS >= lastZero - 0.05,
               (zeroPTS - lastZero) < minMediaStep {
                while let nextFrame = renderSource.dequeueTimedVideoFrame(upTo: upTo, dropBefore: dropBefore) {
                    guard let nextPB = nextFrame.corePixelBuffer else { continue }
                    if nextPB.cvPixelBuffer == nil || !state.useDisplayLayer {
                        stopFeedTimerOnQueue()
                        state.usesMetalFallback = true
                        let handoffFrame = nextFrame
                        DispatchQueue.main.async { [weak owner = self.owner] in
                            MainActor.assumeIsolated {
                                owner?.handoffToMetalFallback(firstFrame: handoffFrame)
                            }
                        }
                        return
                    }
                    frame = nextFrame
                    zeroTime = Self.zeroBasedTime(for: frame.cmtime, startTime: anchor.startTime)
                    zeroPTS = zeroTime.seconds
                    if zeroPTS < lastZero - 0.05 || (zeroPTS - lastZero) >= minMediaStep {
                        break
                    }
                }
            }

            guard let corePixelBuffer = frame.corePixelBuffer,
                  let imageBuffer = corePixelBuffer.cvPixelBuffer else {
                continue
            }

            if let lastZero = state.lastEnqueuedZeroPTS, zeroPTS < lastZero - 0.05 {
                layerRef.flush()
                let resetHost = CMClockGetTime(CMClockGetHostTimeClock())
                try? timebase.setRateAndAnchorTime(rate: nominalRate, anchorTime: zeroTime, referenceTime: resetHost)
                state.lastTimebaseRate = nominalRate
                state.lastEnqueuedZeroPTS = nil
                timebaseNow = zeroPTS
            }

            let par = corePixelBuffer.size
            let sar = corePixelBuffer.aspectRatio
            if let dar = state.options.customizeDar(sar: sar, par: par) {
                imageBuffer.aspectRatio = CGSize(width: dar.width, height: dar.height * par.width / par.height)
            }

            if state.formatDescription == nil || !imageBuffer.matche(formatDescription: state.formatDescription!) {
                state.formatDescription = imageBuffer.formatDescription
                formatChanged = true
            }
            if state.fps != frame.fps || state.isDovi != frame.isDovi {
                state.fps = frame.fps
                state.isDovi = frame.isDovi
                formatChanged = true
            }
            updatedFPS = state.fps
            updatedIsDovi = state.isDovi
            updatedFormatDescription = state.formatDescription

            guard let formatDesc = state.formatDescription else { continue }
            let frameDuration = Self.sampleDuration(for: frame)
            let result = AVSampleBufferDisplayView.enqueue(
                on: layerRef,
                imageBuffer: imageBuffer,
                formatDescription: formatDesc,
                time: zeroTime,
                duration: frameDuration,
                displayImmediately: false
            )
            switch result {
            case .enqueued:
                state.lastEnqueuedZeroPTS = zeroPTS
                state.lastEnqueuedZeroCMTime = zeroTime
                state.lastWallEnqueueTime = CACurrentMediaTime()
                state.lastEnqueuedPixelBuffer = corePixelBuffer
                renderSource.setVideo(time: frame.cmtime, position: frame.position)
            case .backpressure:
                break
            case .failed:
                DispatchQueue.main.async { [weak owner = self.owner] in
                    MainActor.assumeIsolated {
                        guard let owner, !owner.isInvalidatedOnMain else { return }
                        owner.recoverDisplayLayerIfNeeded()
                    }
                }
                return
            }
            if result == .backpressure {
                break
            }
        }

        if formatChanged {
            updateFeedTimerIntervalOnQueue()
            DispatchQueue.main.async { [weak owner = self.owner] in
                MainActor.assumeIsolated {
                    guard let owner, !owner.isInvalidatedOnMain else { return }
                    owner.applyMetadataOnMain(fps: updatedFPS, isDovi: updatedIsDovi, formatDescription: updatedFormatDescription)
                }
            }
        }
    }
}

public final class MetalPlayView: UIView, VideoOutput {
    private var lastAcceptedFrame: CMTime?
    private var lastPresentedFrame: CMTime?
    private var outputGeneration = UUID()
    private var waitGeneration = UUID()
    private var invalidated = false
    fileprivate var isInvalidatedOnMain: Bool { invalidated }
    private var failed = false
    private var finished = false
    private var legacyPreview = false
    private var isPlayingOnMain = false
    private let feeder: VideoFrameFeeder
    public var displayLayer: AVSampleBufferDisplayLayer {
        displayView.displayLayer
    }

    var isUsingDisplayLayerForPresentation: Bool {
        !displayView.isHidden && !feeder.sync { $0.usesMetalFallback }
    }

    private var isDovi: Bool = false
    private var formatDescription: CMVideoFormatDescription?
    private var fps = Float(60)

    public private(set) var pixelBuffer: PixelBufferProtocol?
    private var metalDisplayLink: CADisplayLink?
    public var options: KSOptions {
        didSet {
            let useDisplayLayer = options.isUseDisplayLayer()
            let currentOptions = options
            feeder.sync {
                $0.options = currentOptions
                $0.useDisplayLayer = useDisplayLayer
            }
        }
    }
    public var playbackRate: Float = 1 {
        didSet {
            feeder.updatePlaybackRate(playbackRate)
        }
    }
    public weak var renderSource: OutputRenderSourceDelegate? {
        didSet {
            let source = renderSource
            feeder.sync { $0.renderSource = source }
        }
    }
    // AVSampleBufferAudioRenderer AVSampleBufferRenderSynchronizer AVSampleBufferDisplayLayer
    var displayView = AVSampleBufferDisplayView() {
        didSet {
            displayLayerDelegate?.change(displayLayer: displayView.displayLayer)
        }
    }

    private var metalView: MetalView?
    public var videoRotationDegrees: Int = 0 {
        didSet {
            if videoRotationDegrees != oldValue {
                layoutVideoContentViews()
            }
        }
    }
    public weak var displayLayerDelegate: DisplayLayerDelegate?
    public init(options: KSOptions) {
        self.options = options
        let useDisplayLayer = options.isUseDisplayLayer()
        feeder = VideoFrameFeeder(options: options, useDisplayLayer: useDisplayLayer)
        super.init(frame: .zero)
        feeder.owner = self
        addSubview(displayView)
        layoutVideoContentViews()
        videoOutputPaused = options.startWithVideoDecodingPaused
        let initialLayer = displayView.displayLayer
        let initialTimebase = initialLayer.controlTimebase
        let suspended = videoOutputPaused
        feeder.sync { state in
            state.layerRef = initialLayer
            state.timebase = initialTimebase
            state.isSuspended = suspended
        }
        pause()
    }

    private var videoOutputPaused = false
    private var needsMetalClearOnForeground = false
    private var backgroundSuspended = false
    private var needsForegroundRestore = false

    @MainActor
    public func setBackgroundSuspended(_ suspended: Bool) {
        backgroundSuspended = suspended
        let isSuspended = backgroundSuspended || videoOutputPaused
        feeder.sync { $0.isSuspended = isSuspended }
        if suspended {
            needsForegroundRestore = true
            pause()
            cancelPendingFrame()
        } else {
            if needsMetalClearOnForeground {
                needsMetalClearOnForeground = false
                metalView?.clear()
            }
            restorePausedFrameIfNeeded()
        }
    }

    @MainActor
    public func setVideoOutputPaused(_ paused: Bool) {
        videoOutputPaused = paused
        let isSuspended = backgroundSuspended || videoOutputPaused
        feeder.sync { $0.isSuspended = isSuspended }
        if paused {
            pause()
            cancelPendingFrame()
        } else if needsMetalClearOnForeground {
            needsMetalClearOnForeground = false
            metalView?.clear()
        }
    }

    @MainActor
    public func recoverDisplayLayerIfNeeded() {
        var didFlush = false
        if #available(macOS 11.0, iOS 14, tvOS 14, *), displayLayer.requiresFlushToResumeDecoding {
            displayLayer.flush()
            didFlush = true
        }
        if displayLayer.status == .failed {
            rebuildDisplayView()
        } else if didFlush {
            feeder.sync { $0.lastEnqueuedZeroPTS = nil }
        }
    }

    public func play() {
        guard !invalidated, !backgroundSuspended, !videoOutputPaused else { return }
        isPlayingOnMain = true
        let useDisplayLayer = options.isUseDisplayLayer()
        let shouldUseMetal = !useDisplayLayer || feeder.sync { $0.usesMetalFallback }
        if shouldUseMetal {
            let link = ensureMetalDisplayLink()
            link.isPaused = false
            return
        }
        feeder.startFeeding(useDisplayLayer: useDisplayLayer, rate: playbackRate, fallbackAnchor: lastAcceptedFrame)
    }

    public func pause() {
        isPlayingOnMain = false
        metalDisplayLink?.isPaused = true
        let snapshot = feeder.pauseFeeding()
        if let pb = snapshot.pixelBuffer {
            pixelBuffer = pb
        }
        if let zeroCMTime = snapshot.zeroCMTime {
            lastAcceptedFrame = zeroCMTime
        }
    }

    @available(*, unavailable)
    required init(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func prepareMetalView() -> MetalView? {
        if let metalView { return metalView }
        guard MTLCreateSystemDefaultDevice() != nil else { return nil }
        let view = MetalView()
        view.contentMode = contentMode
        view.isHidden = true
        addSubview(view)
        metalView = view
        layoutVideoContentViews()
        return view
    }

    override public func didAddSubview(_ subview: UIView) {
        super.didAddSubview(subview)
        subview.translatesAutoresizingMaskIntoConstraints = true
    }

    #if canImport(UIKit)
    override public func layoutSubviews() {
        super.layoutSubviews()
        layoutVideoContentViews()
    }
    #else
    override public func layout() {
        super.layout()
        layoutVideoContentViews()
    }
    #endif

    private func layoutVideoContentViews() {
        applyVideoLayout(to: displayView)
        if let metalView {
            applyVideoLayout(to: metalView)
        }
    }

    private func applyVideoLayout(to contentView: UIView) {
        let normalized = ((videoRotationDegrees % 360) + 360) % 360
        let targetBounds = (normalized == 90 || normalized == 270)
            ? CGRect(x: 0, y: 0, width: bounds.height, height: bounds.width)
            : CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
        let targetCenter = CGPoint(x: bounds.midX, y: bounds.midY)
        #if canImport(UIKit)
        let targetTransform: CGAffineTransform
        switch normalized {
        case 90:
            targetTransform = CGAffineTransform(rotationAngle: .pi / 2)
        case 180:
            targetTransform = CGAffineTransform(rotationAngle: .pi)
        case 270:
            targetTransform = CGAffineTransform(rotationAngle: -.pi / 2)
        default:
            targetTransform = .identity
        }
        contentView.bounds = targetBounds
        contentView.center = targetCenter
        contentView.transform = targetTransform
        #else
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        contentView.wantsLayer = true
        if let layer = contentView.layer {
            let targetTransform: CGAffineTransform
            switch normalized {
            case 90:
                targetTransform = CGAffineTransform(rotationAngle: -.pi / 2)
            case 180:
                targetTransform = CGAffineTransform(rotationAngle: .pi)
            case 270:
                targetTransform = CGAffineTransform(rotationAngle: .pi / 2)
            default:
                targetTransform = .identity
            }
            layer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            layer.bounds = targetBounds
            layer.position = targetCenter
            layer.setAffineTransform(targetTransform)
        } else {
            contentView.frame = bounds
        }
        #endif
    }

    override public var contentMode: ContentMode {
        didSet {
            metalView?.contentMode = contentMode
            switch contentMode {
            case .scaleToFill:
                displayView.displayLayer.videoGravity = .resize
            case .scaleAspectFit, .center:
                displayView.displayLayer.videoGravity = .resizeAspect
            case .scaleAspectFill:
                displayView.displayLayer.videoGravity = .resizeAspectFill
            default:
                break
            }
        }
    }

    #if canImport(UIKit)
    override public func touchesMoved(_ touches: Set<UITouch>, with: UIEvent?) {
        if options.display == .plane {
            super.touchesMoved(touches, with: with)
        } else {
            options.display.touchesMoved(touch: touches.first!)
        }
    }
    #else
    override public func touchesMoved(with event: NSEvent) {
        if options.display == .plane {
            super.touchesMoved(with: event)
        } else {
            options.display.touchesMoved(touch: event.allTouches().first!)
        }
    }
    #endif

    public func flush() {
        flush(removingImage: false)
    }

    public func flush(removingImage: Bool) {
        let wasFeeding = feeder.flushFeeding(removingImage: removingImage)
        metalDisplayLink?.isPaused = true
        outputGeneration = UUID()
        lastAcceptedFrame = nil
        lastPresentedFrame = nil
        if removingImage {
            isPlayingOnMain = false
            pixelBuffer = nil
        }
        if legacyPreview {
            legacyPreview = false
            metalView?.isHidden = true
        }
        if removingImage {
            displayView.displayLayer.flushAndRemoveImage()
            pixelBuffer = nil
            needsForegroundRestore = false
            if !backgroundSuspended && !videoOutputPaused {
                metalView?.clear()
            } else {
                metalView?.isHidden = true
                needsMetalClearOnForeground = true
            }
        } else {
            displayView.displayLayer.flush()
            if wasFeeding && isPlayingOnMain && !invalidated && !backgroundSuspended && !videoOutputPaused {
                play()
            }
        }
    }

    public func invalidate() {
        invalidated = true
        isPlayingOnMain = false
        outputGeneration = UUID()
        feeder.invalidateFeeding()
        metalDisplayLink?.invalidate()
        metalDisplayLink = nil
    }

    public func fail() {
        failed = true
    }

    public func finish() {
        finished = true
    }

    @MainActor
    public func cancelPendingFrame() {
        waitGeneration = UUID()
    }

    public func readNextFrame() {
        guard !invalidated, !videoOutputPaused else { return }
        draw(force: true)
    }

    /// Observe actual native picture output, without starting either output.
    /// Older device OS versions use the existing KS Metal renderer for the
    /// first still image beneath the normal sample-buffer layer.
    @MainActor
    public func waitForFirstFrame() async throws {
        let generation = outputGeneration
        let wait = waitGeneration
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while true {
            try Task.checkCancellation()
            guard !invalidated, !videoOutputPaused, generation == outputGeneration, wait == waitGeneration else { throw FrameOutputError.cancelled }
            guard !failed, displayLayer.status != .failed else { throw FrameOutputError.failed }
            if lastAcceptedFrame == nil {
                readNextFrame()
            }
            if lastAcceptedFrame != nil, let pixelBuffer {
                if pixelBuffer.cvPixelBuffer != nil, options.isUseDisplayLayer() {
                    if #available(iOS 17.4, macOS 14.4, *) {
                        if displayLayer.isReadyForDisplay,
                           let displayed = displayLayer.sampleBufferRenderer.displayedPixelBuffer(),
                           CVPixelBufferGetWidth(displayed) > 0, CVPixelBufferGetHeight(displayed) > 0,
                           let accepted = pixelBuffer.cvPixelBuffer, sameStorage(displayed, accepted) {
                            return
                        }
                    } else if !legacyPreview {
                        #if targetEnvironment(simulator)
                        throw FrameOutputError.presentationUnavailable
                        #else
                        guard let metalView = prepareMetalView() else { throw FrameOutputError.presentationUnavailable }
                        legacyPreview = true
                        metalView.isHidden = false
                        #if canImport(UIKit)
                        insertSubview(metalView, belowSubview: displayView)
                        #else
                        addSubview(metalView, positioned: .below, relativeTo: displayView)
                        #endif
                        let time = lastAcceptedFrame!
                        _ = metalView.draw(pixelBuffer: pixelBuffer, display: options.display,
                                           size: pixelBuffer.size, onPresented: { [weak self] in
                            Task { @MainActor [weak self] in
                                guard let self, generation == self.outputGeneration else { return }
                                self.lastPresentedFrame = time
                            }
                        })
                        #endif
                    }
                }
                if lastPresentedFrame != nil { return }
            }
            if finished, lastAcceptedFrame == nil { throw FrameOutputError.finished }
            guard ContinuousClock.now < deadline else { throw FrameOutputError.timedOut }
            // Apple exposes a displayed-buffer query, not a completion event.
            try await Task.sleep(for: .milliseconds(16))
        }
    }

    /// Renders the frame at the current position without starting playback.
    /// Used after a paused-state seek so the destination picture appears at once.
    @MainActor
    public func waitAndRenderSeekFrame(timeout: Duration = .seconds(5)) async {
        let gen = outputGeneration
        let wait = waitGeneration
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !invalidated, !videoOutputPaused, gen == outputGeneration, !failed, !finished, !Task.isCancelled, wait == waitGeneration, ContinuousClock.now < deadline {
            readNextFrame()
            if lastAcceptedFrame != nil || lastPresentedFrame != nil {
                return
            }
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
        }
    }

    @MainActor
    public func restorePausedFrameIfNeeded() {
        guard !invalidated, !videoOutputPaused, !failed, !finished else { return }
        let missing: Bool
        if #available(iOS 17.4, macOS 14.4, tvOS 17.4, visionOS 1.1, *) {
            missing = displayLayer.sampleBufferRenderer.displayedPixelBuffer() == nil
        } else {
            missing = false
        }
        let requiresFlush: Bool
        if #available(macOS 11.0, iOS 14, tvOS 14, *) {
            requiresFlush = displayLayer.requiresFlushToResumeDecoding
        } else {
            requiresFlush = false
        }
        guard needsForegroundRestore || requiresFlush || displayLayer.status == .failed || missing else { return }
        if displayLayer.status == .failed {
            rebuildDisplayView()
        } else {
            displayLayer.flush()
            feeder.sync { $0.lastEnqueuedZeroPTS = nil }
        }
        needsForegroundRestore = false
        guard let pixelBuffer else { return }
        let time = lastAcceptedFrame ?? .zero
        if let imageBuffer = pixelBuffer.cvPixelBuffer, options.isUseDisplayLayer() {
            displayView.isHidden = false
            metalView?.isHidden = true
            checkFormatDescription(pixelBuffer: pixelBuffer)
            let frameDuration = CMTime(seconds: 1.0 / max(Double(fps), 1.0), preferredTimescale: 600)
            _ = set(pixelBuffer: imageBuffer, time: time, duration: frameDuration, displayImmediately: true)
            let currentFormatDescription = formatDescription
            feeder.sync { state in
                state.lastEnqueuedZeroPTS = time.seconds
                state.lastEnqueuedZeroCMTime = time
                state.lastEnqueuedPixelBuffer = pixelBuffer
                state.formatDescription = currentFormatDescription
                state.lastTimebaseRate = 0
                state.usesMetalFallback = false
            }
        } else if let metalView = prepareMetalView() {
            displayView.isHidden = true
            metalView.isHidden = false
            let size = options.display == .plane ? pixelBuffer.size : KSOptions.sceneSize
            let generation = outputGeneration
            _ = metalView.draw(pixelBuffer: pixelBuffer, display: options.display, size: size, onPresented: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, generation == self.outputGeneration else { return }
                    self.lastPresentedFrame = time
                }
            })
        }
    }

    private func rebuildDisplayView() {
        let contentMode = self.contentMode
        let timebase = displayLayer.controlTimebase
        displayView.removeFromSuperview()
        displayView = AVSampleBufferDisplayView()
        self.contentMode = contentMode
        if let timebase { displayLayer.controlTimebase = timebase }
        addSubview(displayView)
        layoutVideoContentViews()
        let newLayer = displayView.displayLayer
        let newTimebase = newLayer.controlTimebase
        feeder.sync { state in
            state.layerRef = newLayer
            state.timebase = newTimebase
            state.lastEnqueuedZeroPTS = nil
            state.lastTimebaseRate = nil
        }
    }

    private func sameStorage(_ displayed: CVPixelBuffer, _ accepted: CVPixelBuffer) -> Bool {
        if displayed === accepted { return true }
        guard let displayed = CVPixelBufferGetIOSurface(displayed),
              let accepted = CVPixelBufferGetIOSurface(accepted) else { return false }
        // Apple's displayed-buffer query can wrap the same IOSurface in a
        // different CVPixelBuffer object. Identity is the native frame storage.
        return IOSurfaceGetID(displayed.takeUnretainedValue()) == IOSurfaceGetID(accepted.takeUnretainedValue())
    }

    private func ensureMetalDisplayLink() -> CADisplayLink {
        if let metalDisplayLink { return metalDisplayLink }
        let link = CADisplayLink(target: self, selector: #selector(renderMetalFrame(_:)))
        link.add(to: .main, forMode: .common)
        link.isPaused = true
        metalDisplayLink = link
        return link
    }

    @objc private func renderMetalFrame(_ displayLink: AnyObject) {
        guard let link = displayLink as? CADisplayLink else { return }
        let measuredDuration = link.targetTimestamp > link.timestamp ? link.targetTimestamp - link.timestamp : link.duration
        let displayDuration = min(1.0 / 24.0, max(1.0 / 120.0, measuredDuration))
        draw(force: false, targetTimestamp: link.targetTimestamp, displayDuration: displayDuration)
    }
}

extension MetalPlayView {
    @MainActor
    fileprivate func applyMetadataOnMain(fps: Float, isDovi: Bool, formatDescription: CMVideoFormatDescription?) {
        self.fps = fps
        self.isDovi = isDovi
        self.formatDescription = formatDescription
        options.updateVideo(refreshRate: fps, isDovi: isDovi, formatDescription: formatDescription)
    }

    @MainActor
    fileprivate func handoffToMetalFallback(firstFrame: VideoVTBFrame) {
        guard !invalidated, !backgroundSuspended, !videoOutputPaused else { return }
        guard feeder.sync({ $0.usesMetalFallback }) else { return }
        renderToMetalView(frame: firstFrame)
        if isPlayingOnMain {
            let link = ensureMetalDisplayLink()
            link.isPaused = false
        }
    }

    private func renderToMetalView(frame: VideoVTBFrame) {
        guard let framePixelBuffer = frame.corePixelBuffer else { return }
        guard let metalView = prepareMetalView() else {
            failed = true
            return
        }
        pixelBuffer = framePixelBuffer
        isDovi = frame.isDovi
        fps = frame.fps
        let startTime = renderSource?.videoClockAnchor().startTime ?? .zero
        let zeroTime = VideoFrameFeeder.zeroBasedTime(for: frame.cmtime, startTime: startTime)
        let par = framePixelBuffer.size
        let sar = framePixelBuffer.aspectRatio
        if !displayView.isHidden {
            displayView.isHidden = true
            metalView.isHidden = false
            displayView.displayLayer.flushAndRemoveImage()
        }
        let size: CGSize
        if options.display == .plane {
            if let dar = options.customizeDar(sar: sar, par: par) {
                size = CGSize(width: par.width, height: par.width * dar.height / dar.width)
            } else {
                size = CGSize(width: par.width, height: par.height * sar.height / sar.width)
            }
        } else {
            size = KSOptions.sceneSize
        }
        checkFormatDescription(pixelBuffer: framePixelBuffer)
        #if !os(tvOS)
        if #available(iOS 16, *) {
            metalView.metalLayer.edrMetadata = frame.edrMetadata
        }
        #endif
        let generation = outputGeneration
        guard metalView.draw(pixelBuffer: framePixelBuffer, display: options.display, size: size,
                             onPresented: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, generation == self.outputGeneration else { return }
                self.lastPresentedFrame = zeroTime
            }
        }) else { return }
        lastAcceptedFrame = zeroTime
        renderSource?.setVideo(time: frame.cmtime, position: frame.position)
    }

    private func draw(force: Bool, targetTimestamp: TimeInterval = CACurrentMediaTime(), displayDuration: TimeInterval = 1.0 / 60.0) {
        guard !invalidated, !backgroundSuspended, !videoOutputPaused else { return }
        autoreleasepool {
            guard let frame = renderSource?.getVideoOutputRender(force: force, targetTimestamp: force || targetTimestamp <= 0 ? CACurrentMediaTime() : targetTimestamp, displayDuration: displayDuration) else {
                return
            }
            guard let framePixelBuffer = frame.corePixelBuffer else {
                return
            }
            let startTime = renderSource?.videoClockAnchor().startTime ?? .zero
            let zeroTime = VideoFrameFeeder.zeroBasedTime(for: frame.cmtime, startTime: startTime)
            if let imageBuffer = framePixelBuffer.cvPixelBuffer, options.isUseDisplayLayer(), force || !feeder.sync({ $0.usesMetalFallback }) {
                pixelBuffer = framePixelBuffer
                let metadataChanged = fps != frame.fps || isDovi != frame.isDovi
                isDovi = frame.isDovi
                fps = frame.fps
                let par = framePixelBuffer.size
                let sar = framePixelBuffer.aspectRatio
                if displayView.isHidden {
                    displayView.isHidden = false
                    metalView?.isHidden = true
                    metalView?.clear()
                }
                if let dar = options.customizeDar(sar: sar, par: par) {
                    imageBuffer.aspectRatio = CGSize(width: dar.width, height: dar.height * par.width / par.height)
                }
                let formatUpdated = checkFormatDescription(pixelBuffer: imageBuffer)
                if metadataChanged && !formatUpdated {
                    options.updateVideo(refreshRate: fps, isDovi: isDovi, formatDescription: formatDescription)
                }
                let frameDuration = VideoFrameFeeder.sampleDuration(for: frame)
                guard set(pixelBuffer: imageBuffer, time: zeroTime, duration: frameDuration, displayImmediately: true) else { return }
                let currentFormatDescription = formatDescription
                let currentFPS = fps
                let currentIsDovi = isDovi
                feeder.sync { state in
                    state.formatDescription = currentFormatDescription
                    state.fps = currentFPS
                    state.isDovi = currentIsDovi
                    state.lastEnqueuedZeroPTS = zeroTime.seconds
                    state.lastEnqueuedZeroCMTime = zeroTime
                    state.lastWallEnqueueTime = CACurrentMediaTime()
                    state.lastEnqueuedPixelBuffer = framePixelBuffer
                    state.lastTimebaseRate = 0
                    state.usesMetalFallback = false
                }
                lastAcceptedFrame = zeroTime
                renderSource?.setVideo(time: frame.cmtime, position: frame.position)
            } else {
                feeder.sync { state in
                    state.usesMetalFallback = true
                    state.fps = frame.fps
                    state.isDovi = frame.isDovi
                    state.lastEnqueuedPixelBuffer = framePixelBuffer
                    state.lastEnqueuedZeroCMTime = zeroTime
                }
                renderToMetalView(frame: frame)
            }
        }
    }

    @discardableResult
    private func checkFormatDescription(pixelBuffer: PixelBufferProtocol) -> Bool {
        var changed = false
        if formatDescription == nil || !pixelBuffer.matche(formatDescription: formatDescription!) {
            formatDescription = pixelBuffer.formatDescription
            options.updateVideo(refreshRate: fps, isDovi: isDovi, formatDescription: formatDescription)
            changed = true
        }
        if displayView.displayLayer.status == .failed {
            rebuildDisplayView()
        }
        return changed
    }

    private func set(pixelBuffer: CVPixelBuffer, time: CMTime, duration: CMTime, displayImmediately: Bool) -> Bool {
        guard let formatDescription else { return false }
        if displayView.enqueue(
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            time: time,
            duration: duration,
            displayImmediately: displayImmediately
        ) {
            return true
        }
        replaceDisplayViewSeamlessly(
            imageBuffer: pixelBuffer,
            formatDescription: formatDescription,
            time: time,
            duration: duration,
            displayImmediately: displayImmediately
        )
        return true
    }

    private func replaceDisplayViewSeamlessly(
        imageBuffer: CVPixelBuffer,
        formatDescription: CMVideoFormatDescription,
        time: CMTime,
        duration: CMTime,
        displayImmediately: Bool
    ) {
        let nextView = AVSampleBufferDisplayView()
        applyVideoLayout(to: nextView)
        switch contentMode {
        case .scaleToFill: nextView.displayLayer.videoGravity = .resize
        case .scaleAspectFit, .center: nextView.displayLayer.videoGravity = .resizeAspect
        case .scaleAspectFill: nextView.displayLayer.videoGravity = .resizeAspectFill
        default: break
        }
        if let timebase = displayView.displayLayer.controlTimebase ?? nextView.displayLayer.controlTimebase {
            nextView.displayLayer.controlTimebase = timebase
        }
        _ = nextView.enqueue(
            imageBuffer: imageBuffer,
            formatDescription: formatDescription,
            time: time,
            duration: duration,
            displayImmediately: displayImmediately
        )
        addSubview(nextView)
        let oldView = displayView
        displayView = nextView
        layoutVideoContentViews()
        oldView.removeFromSuperview()
        let newLayer = displayView.displayLayer
        let newTimebase = newLayer.controlTimebase
        feeder.sync { state in
            state.layerRef = newLayer
            state.timebase = newTimebase
            state.lastEnqueuedZeroPTS = displayImmediately ? time.seconds : nil
            state.lastEnqueuedZeroCMTime = displayImmediately ? time : nil
            state.lastTimebaseRate = displayImmediately ? 0 : nil
        }
    }

}

class MetalView: UIView {
    private let render = MetalRender()
    #if canImport(UIKit)
    override public class var layerClass: AnyClass { CAMetalLayer.self }
    #endif
    var metalLayer: CAMetalLayer {
        // swiftlint:disable force_cast
        layer as! CAMetalLayer
        // swiftlint:enable force_cast
    }

    init() {
        super.init(frame: .zero)
        #if !canImport(UIKit)
        layer = CAMetalLayer()
        #endif
        metalLayer.device = MetalRender.device
        metalLayer.framebufferOnly = true
//        metalLayer.displaySyncEnabled = false
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func clear() {
        #if os(iOS)
        guard UIApplication.shared.applicationState != .background else { return }
        #endif
        if let drawable = metalLayer.nextDrawable() {
            render.clear(drawable: drawable)
        }
    }

    func draw(pixelBuffer: PixelBufferProtocol, display: DisplayEnum, size: CGSize,
              onPresented: (() -> Void)? = nil) -> Bool {
        #if os(iOS)
        guard UIApplication.shared.applicationState != .background else { return false }
        #endif
        metalLayer.drawableSize = size
        metalLayer.pixelFormat = KSOptions.colorPixelFormat(bitDepth: pixelBuffer.bitDepth)
        let colorspace = pixelBuffer.colorspace
        if colorspace != nil, metalLayer.colorspace != colorspace {
            metalLayer.colorspace = colorspace
            KSLog("[video] CAMetalLayer colorspace \(String(describing: colorspace))")
            #if !os(tvOS)
            if #available(iOS 16.0, *) {
                if let name = colorspace?.name, name != CGColorSpace.sRGB {
                    #if os(macOS)
                    metalLayer.wantsExtendedDynamicRangeContent = window?.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0 > 1.0
                    #else
                    metalLayer.wantsExtendedDynamicRangeContent = true
                    #endif
                } else {
                    metalLayer.wantsExtendedDynamicRangeContent = false
                }
                KSLog("[video] CAMetalLayer wantsExtendedDynamicRangeContent \(metalLayer.wantsExtendedDynamicRangeContent)")
            }
            #endif
        }
        guard let drawable = metalLayer.nextDrawable() else {
            KSLog("[video] CAMetalLayer not readyForMoreMediaData")
            return false
        }
        return render.draw(pixelBuffer: pixelBuffer, display: display, drawable: drawable, onPresented: onPresented)
    }
}

class AVSampleBufferDisplayView: UIView {
    #if canImport(UIKit)
    override public class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    #endif
    var displayLayer: AVSampleBufferDisplayLayer {
        // swiftlint:disable force_cast
        layer as! AVSampleBufferDisplayLayer
        // swiftlint:enable force_cast
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        #if !canImport(UIKit)
        layer = AVSampleBufferDisplayLayer()
        #endif
        var controlTimebase: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &controlTimebase)
        if let controlTimebase {
            displayLayer.controlTimebase = controlTimebase
            CMTimebaseSetTime(controlTimebase, time: .zero)
            CMTimebaseSetRate(controlTimebase, rate: 0)
        }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    nonisolated fileprivate static func enqueue(
        on layer: AVSampleBufferDisplayLayer,
        imageBuffer: CVPixelBuffer,
        formatDescription: CMVideoFormatDescription,
        time: CMTime,
        duration: CMTime,
        displayImmediately: Bool
    ) -> SampleBufferEnqueueResult {
        if layer.status == .failed {
            if displayImmediately {
                layer.flushAndRemoveImage()
                if layer.status == .failed { return .failed }
            } else {
                return .failed
            }
        }
        if #available(macOS 11.0, iOS 14, tvOS 14, *), layer.requiresFlushToResumeDecoding {
            if displayImmediately {
                layer.flush()
            } else {
                return .failed
            }
        }
        if !displayImmediately && !layer.isReadyForMoreMediaData {
            return .backpressure
        }
        let timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: imageBuffer,
            formatDescription: formatDescription,
            sampleTiming: [timing],
            sampleBufferOut: &sampleBuffer
        )
        guard let sampleBuffer else { return .failed }
        if displayImmediately {
            if let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) as? [NSMutableDictionary],
               let dictionary = attachmentsArray.first {
                dictionary[kCMSampleAttachmentKey_DisplayImmediately] = true
            }
            if let timebase = layer.controlTimebase {
                CMTimebaseSetRate(timebase, rate: 0)
                CMTimebaseSetTime(timebase, time: time)
            }
            if !layer.isReadyForMoreMediaData {
                layer.flush()
            }
        }
        layer.enqueue(sampleBuffer)
        return layer.status == .failed ? .failed : .enqueued
    }

    func enqueue(
        imageBuffer: CVPixelBuffer,
        formatDescription: CMVideoFormatDescription,
        time: CMTime,
        duration: CMTime,
        displayImmediately: Bool
    ) -> Bool {
        Self.enqueue(
            on: displayLayer,
            imageBuffer: imageBuffer,
            formatDescription: formatDescription,
            time: time,
            duration: duration,
            displayImmediately: displayImmediately
        ) == .enqueued
    }
}

#if os(macOS)
import CoreVideo

class CADisplayLink {
    private let displayLink: CVDisplayLink
    private var runloop: RunLoop?
    private var mode = RunLoop.Mode.default
    public var preferredFramesPerSecond = 60
    @available(macOS 12.0, *)
    public var preferredFrameRateRange: CAFrameRateRange {
        get {
            CAFrameRateRange()
        }
        set {}
    }

    public var timestamp: TimeInterval {
        var timeStamp = CVTimeStamp()
        if CVDisplayLinkGetCurrentTime(displayLink, &timeStamp) == kCVReturnSuccess, (timeStamp.flags & CVTimeStampFlags.hostTimeValid.rawValue) != 0 {
            return TimeInterval(timeStamp.hostTime / NSEC_PER_SEC)
        }
        return 0
    }

    public var duration: TimeInterval {
        CVDisplayLinkGetActualOutputVideoRefreshPeriod(displayLink)
    }

    public var targetTimestamp: TimeInterval {
        duration + timestamp
    }

    public var isPaused: Bool {
        get {
            !CVDisplayLinkIsRunning(displayLink)
        }
        set {
            if newValue {
                CVDisplayLinkStop(displayLink)
            } else {
                CVDisplayLinkStart(displayLink)
            }
        }
    }

    public init(target: NSObject, selector: Selector) {
        var displayLink: CVDisplayLink?
        CVDisplayLinkCreateWithActiveCGDisplays(&displayLink)
        self.displayLink = displayLink!
        CVDisplayLinkSetOutputHandler(self.displayLink) { [weak self] _, _, _, _, _ in
            guard let self else { return kCVReturnSuccess }
            self.runloop?.perform(selector, target: target, argument: self, order: 0, modes: [self.mode])
            return kCVReturnSuccess
        }
        CVDisplayLinkStart(self.displayLink)
    }

    public init(block: @escaping (() -> Void)) {
        var displayLink: CVDisplayLink?
        CVDisplayLinkCreateWithActiveCGDisplays(&displayLink)
        self.displayLink = displayLink!
        CVDisplayLinkSetOutputHandler(self.displayLink) { _, _, _, _, _ in
            block()
            return kCVReturnSuccess
        }
        CVDisplayLinkStart(self.displayLink)
    }

    open func add(to runloop: RunLoop, forMode mode: RunLoop.Mode) {
        self.runloop = runloop
        self.mode = mode
    }

    public func invalidate() {
        isPaused = true
        runloop = nil
        CVDisplayLinkSetOutputHandler(displayLink) { _, _, _, _, _ in
            kCVReturnError
        }
    }
}
#endif
