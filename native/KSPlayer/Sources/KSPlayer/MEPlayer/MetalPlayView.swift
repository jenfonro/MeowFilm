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

public final class MetalPlayView: UIView, VideoOutput {
    private var lastAcceptedFrame: CMTime?
    private var lastPresentedFrame: CMTime?
    private var outputGeneration = UUID()
    private var waitGeneration = UUID()
    private var invalidated = false
    private var failed = false
    private var finished = false
    private var legacyPreview = false
    public var displayLayer: AVSampleBufferDisplayLayer {
        displayView.displayLayer
    }

    private var isDovi: Bool = false
    private var formatDescription: CMFormatDescription? {
        didSet {
            options.updateVideo(refreshRate: fps, isDovi: isDovi, formatDescription: formatDescription)
        }
    }

    private var fps = Float(60) {
        didSet {
            if fps != oldValue {
                updateDisplayLinkFrameRateRange()
                options.updateVideo(refreshRate: fps, isDovi: isDovi, formatDescription: formatDescription)
            }
        }
    }

    public private(set) var pixelBuffer: PixelBufferProtocol?
    /// 用displayLink会导致锁屏无法draw，
    /// 用DispatchSourceTimer的话，在播放4k视频的时候repeat的时间会变长,
    /// 用MTKView的draw(in:)也是不行，会卡顿
    private var displayLink: CADisplayLink!
    private var lastTimebaseTime: CMTime?
    private var lastTimebaseRate: Double?
//    private let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
    public var options: KSOptions
    public var playbackRate: Float = 1 {
        didSet {
            updateDisplayLinkFrameRateRange()
            if let timebase = displayLayer.controlTimebase, !displayLink.isPaused {
                CMTimebaseSetRate(timebase, rate: Double(playbackRate))
            }
        }
    }
    public weak var renderSource: OutputRenderSourceDelegate?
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
        super.init(frame: .zero)
        addSubview(displayView)
        layoutVideoContentViews()
        //        displayLink = CADisplayLink(block: renderFrame)
        displayLink = CADisplayLink(target: self, selector: #selector(renderFrame(_:)))
        // 一定要用common。不然在视频上面操作view的话，那就会卡顿了。
        displayLink.add(to: .main, forMode: .common)
        updateDisplayLinkFrameRateRange()
        videoOutputPaused = options.startWithVideoDecodingPaused
        pause()
    }

    private var videoOutputPaused = false
    private var needsMetalClearOnForeground = false
    private var backgroundSuspended = false
    private var needsForegroundRestore = false

    @MainActor
    public func setBackgroundSuspended(_ suspended: Bool) {
        backgroundSuspended = suspended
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
        if displayLayer.requiresFlushToResumeDecoding { displayLayer.flush() }
        if displayLayer.status == .failed { rebuildDisplayView() }
    }

    public func play() {
        guard !backgroundSuspended, !videoOutputPaused else { return }
        let rate = Double(playbackRate)
        if let timebase = displayLayer.controlTimebase {
            let anchor = lastAcceptedFrame ?? lastTimebaseTime
            if let anchor { CMTimebaseSetTime(timebase, time: anchor) }
            CMTimebaseSetRate(timebase, rate: rate)
        }
        lastTimebaseRate = rate
        if let lastAcceptedFrame { lastTimebaseTime = lastAcceptedFrame }
        displayLink.isPaused = false
    }

    public func pause() {
        displayLink.isPaused = true
        if let timebase = displayLayer.controlTimebase {
            let time = CMTimebaseGetTime(timebase)
            if time.isValid { lastTimebaseTime = time }
            CMTimebaseSetRate(timebase, rate: 0)
        }
        lastTimebaseRate = 0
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
        outputGeneration = UUID()
        lastAcceptedFrame = nil
        lastPresentedFrame = nil
        lastTimebaseTime = nil
        if removingImage { pixelBuffer = nil }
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
        }
    }

    public func invalidate() {
        invalidated = true
        outputGeneration = UUID()
        displayLink.invalidate()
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
        guard needsForegroundRestore || displayLayer.requiresFlushToResumeDecoding || displayLayer.status == .failed || missing else { return }
        if displayLayer.status == .failed { rebuildDisplayView() } else { displayLayer.flush() }
        needsForegroundRestore = false
        guard let pixelBuffer else { return }
        let time = lastAcceptedFrame ?? .zero
        if let imageBuffer = pixelBuffer.cvPixelBuffer, options.isUseDisplayLayer() {
            displayView.isHidden = false
            metalView?.isHidden = true
            checkFormatDescription(pixelBuffer: pixelBuffer)
            _ = set(pixelBuffer: imageBuffer, time: time)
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
        lastTimebaseTime = nil
        lastTimebaseRate = nil
        let contentMode = self.contentMode
        let timebase = displayLayer.controlTimebase
        displayView.removeFromSuperview()
        displayView = AVSampleBufferDisplayView()
        self.contentMode = contentMode
        if let timebase { displayLayer.controlTimebase = timebase }
        addSubview(displayView)
        layoutVideoContentViews()
    }

    private func sameStorage(_ displayed: CVPixelBuffer, _ accepted: CVPixelBuffer) -> Bool {
        if displayed === accepted { return true }
        guard let displayed = CVPixelBufferGetIOSurface(displayed),
              let accepted = CVPixelBufferGetIOSurface(accepted) else { return false }
        // Apple's displayed-buffer query can wrap the same IOSurface in a
        // different CVPixelBuffer object. Identity is the native frame storage.
        return IOSurfaceGetID(displayed.takeUnretainedValue()) == IOSurfaceGetID(accepted.takeUnretainedValue())
    }

//    deinit {
//        print()
//    }
    @objc private func renderFrame(_ displayLink: AnyObject) {
        guard let link = displayLink as? CADisplayLink else { return }
        let measuredDuration = link.targetTimestamp > link.timestamp ? link.targetTimestamp - link.timestamp : link.duration
        let displayDuration = min(1.0 / 24.0, max(1.0 / 120.0, measuredDuration))
        draw(force: false, targetTimestamp: link.targetTimestamp, displayDuration: displayDuration)
    }
}

extension MetalPlayView {
    private func updateDisplayLinkFrameRateRange() {
        let effectiveFPS = Float(min(120.0, max(24.0, ceil(Double(max(fps, 24)) * Double(max(playbackRate, 0.5))))))
        if #available(iOS 15.0, tvOS 15.0, macOS 14.0, *) {
            displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: min(effectiveFPS, 24), maximum: 120, preferred: effectiveFPS)
        } else {
            displayLink.preferredFramesPerSecond = Int(effectiveFPS)
        }
    }

    private func draw(force: Bool, targetTimestamp: TimeInterval = CACurrentMediaTime(), displayDuration: TimeInterval = 1.0 / 60.0) {
        guard !invalidated, !backgroundSuspended, !videoOutputPaused else { return }
        autoreleasepool {
            guard let frame = renderSource?.getVideoOutputRender(force: force, targetTimestamp: force || targetTimestamp <= 0 ? CACurrentMediaTime() : targetTimestamp, displayDuration: displayDuration) else {
                return
            }
            pixelBuffer = frame.corePixelBuffer
            guard let pixelBuffer else {
                return
            }
            isDovi = frame.isDovi
            fps = frame.fps
            let cmtime = frame.cmtime
            let par = pixelBuffer.size
            let sar = pixelBuffer.aspectRatio
            if let pixelBuffer = pixelBuffer.cvPixelBuffer, options.isUseDisplayLayer() {
                if displayView.isHidden {
                    displayView.isHidden = false
                    metalView?.isHidden = true
                    metalView?.clear()
                }
                if let dar = options.customizeDar(sar: sar, par: par) {
                    pixelBuffer.aspectRatio = CGSize(width: dar.width, height: dar.height * par.width / par.height)
                }
                checkFormatDescription(pixelBuffer: pixelBuffer)
                guard set(pixelBuffer: pixelBuffer, time: cmtime) else { return }
            } else {
                guard let metalView = prepareMetalView() else {
                    failed = true
                    return
                }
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
                checkFormatDescription(pixelBuffer: pixelBuffer)
                #if !os(tvOS)
                if #available(iOS 16, *) {
                    metalView.metalLayer.edrMetadata = frame.edrMetadata
                }
                #endif
                let generation = outputGeneration
                guard metalView.draw(pixelBuffer: pixelBuffer, display: options.display, size: size,
                                     onPresented: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, generation == self.outputGeneration else { return }
                        self.lastPresentedFrame = cmtime
                    }
                }) else { return }
            }
            lastAcceptedFrame = cmtime
            renderSource?.setVideo(time: cmtime, position: frame.position)
        }
    }

    private func checkFormatDescription(pixelBuffer: PixelBufferProtocol) {
        if formatDescription == nil || !pixelBuffer.matche(formatDescription: formatDescription!) {
            formatDescription = pixelBuffer.formatDescription
        }
        if displayView.displayLayer.status == .failed {
            rebuildDisplayView()
        }
    }

    private func set(pixelBuffer: CVPixelBuffer, time: CMTime) -> Bool {
        guard let formatDescription else { return false }
        if let timebase = displayView.displayLayer.controlTimebase {
            let rate = displayLink.isPaused ? 0 : Double(playbackRate)
            let needsAnchor = lastTimebaseTime == nil || lastTimebaseRate != rate
                || abs(CMTimeGetSeconds(CMTimeSubtract(CMTimebaseGetTime(timebase), time))) > 0.25
            if needsAnchor {
                CMTimebaseSetTime(timebase, time: time)
                CMTimebaseSetRate(timebase, rate: rate)
                lastTimebaseTime = time
                lastTimebaseRate = rate
            }
        }
        if displayView.enqueue(imageBuffer: pixelBuffer, formatDescription: formatDescription, time: time) { return true }
        replaceDisplayViewSeamlessly(imageBuffer: pixelBuffer, formatDescription: formatDescription, time: time)
        return true
    }

    private func replaceDisplayViewSeamlessly(imageBuffer: CVPixelBuffer, formatDescription: CMVideoFormatDescription, time: CMTime) {
        let nextView = AVSampleBufferDisplayView()
        applyVideoLayout(to: nextView)
        switch contentMode {
        case .scaleToFill: nextView.displayLayer.videoGravity = .resize
        case .scaleAspectFit, .center: nextView.displayLayer.videoGravity = .resizeAspect
        case .scaleAspectFill: nextView.displayLayer.videoGravity = .resizeAspectFill
        default: break
        }
        let rate = displayLink.isPaused ? 0 : Double(playbackRate)
        if let timebase = displayView.displayLayer.controlTimebase ?? nextView.displayLayer.controlTimebase {
            nextView.displayLayer.controlTimebase = timebase
            CMTimebaseSetTime(timebase, time: time)
            CMTimebaseSetRate(timebase, rate: rate)
        }
        lastTimebaseTime = time
        lastTimebaseRate = rate
        _ = nextView.enqueue(imageBuffer: imageBuffer, formatDescription: formatDescription, time: time)
        addSubview(nextView)
        let oldView = displayView
        displayView = nextView
        layoutVideoContentViews()
        oldView.removeFromSuperview()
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

    func enqueue(imageBuffer: CVPixelBuffer, formatDescription: CMVideoFormatDescription, time: CMTime) -> Bool {
        if displayLayer.status == .failed {
            displayLayer.flushAndRemoveImage()
            if displayLayer.status == .failed { return false }
        }
        if #available(macOS 11.0, iOS 14, tvOS 14, *), displayLayer.requiresFlushToResumeDecoding {
            displayLayer.flush()
        }
        let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: imageBuffer, formatDescription: formatDescription, sampleTiming: [timing], sampleBufferOut: &sampleBuffer)
        guard let sampleBuffer else { return false }
        if let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: true) as? [NSMutableDictionary], let dictionary = attachmentsArray.first {
            dictionary[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        if !displayLayer.isReadyForMoreMediaData { displayLayer.flush() }
        displayLayer.enqueue(sampleBuffer)
        return displayLayer.status != .failed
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
