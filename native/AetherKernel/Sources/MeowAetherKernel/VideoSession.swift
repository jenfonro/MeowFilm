import Foundation
import Combine
import IOSurface
@preconcurrency import AVFoundation
internal import AetherEngine
#if os(iOS)
import UIKit
#else
import AppKit
#endif

public enum AetherVideoFailure: Error, Equatable, Sendable {
    case cancelled, unsupportedFormat, inputFailed, outputFailed, timedOut, seekFailed
}

public struct AetherVideoChapter: Equatable, Sendable {
    public let title: String
    public let start: Double
    public let end: Double
}

public struct AetherVideoTrack: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case audio, subtitle }
    public let id: Int
    public let kind: Kind
    public let name: String
    public let codec: String
    public let language: String?
    public let isEnabled: Bool
}

public struct AetherVideoDiagnostics: Equatable, Sendable {
    public let videoFormat: String
    public let dolbyVisionProfile: Int?
    public let bufferedSeconds: Double
    public let isBuffering: Bool
    public let hardwareDecoding: Bool?
    public let displayFPS: Double
    public let videoPixelFormat: String?
    public let pipeline: String?
    public let droppedFrames: UInt64
    public let avSyncDiffSeconds: Double
}

private final class AetherLogSinkBox: @unchecked Sendable {
    static let shared = AetherLogSinkBox()
    private let lock = NSLock()
    private var handler: AetherVideoSession.LogHandler?

    func set(_ handler: AetherVideoSession.LogHandler?) {
        lock.lock()
        self.handler = handler
        lock.unlock()
        if handler != nil {
            EngineLog.structuredHandler = Self.makeNonisolatedBridge()
        } else {
            EngineLog.structuredHandler = nil
        }
    }

    /// Created in a nonisolated static context so Swift 6 never attaches @MainActor isolation
    /// to EngineLog.structuredHandler (which executes on FFmpeg / demux / muxer background threads).
    private static func makeNonisolatedBridge() -> (String, EngineLog.Category, EngineLog.Level) -> Void {
        return { line, category, _ in
            AetherLogSinkBox.shared.emit(category: category.rawValue, line: line)
        }
    }

    private func emit(category: String, line: String) {
        lock.lock()
        let sink = handler
        lock.unlock()
        guard let sink else { return }
        sink(category, Self.redact(line))
    }

    /// Strips URLs, Cookie/Authorization/token headers and query secrets from Aether internal logs
    /// before forwarding them into `--debug` (matches MeowVideoKernel and Windows FilmKernel redaction).
    private static func redact(_ input: String) -> String {
        var text = input
        // Replace full URLs (http/https/rtsp/rtmp/file) up to whitespace or delimiter.
        let urlRange = NSRange(text.startIndex..<text.endIndex, in: text)
        text = urlRegex.stringByReplacingMatches(in: text, options: [], range: urlRange, withTemplate: "<redacted-url>")
        // Replace sensitive header/credential assignments (Cookie, Authorization, Set-Cookie, token, key, sig, auth).
        let credRange = NSRange(text.startIndex..<text.endIndex, in: text)
        text = credRegex.stringByReplacingMatches(in: text, options: [], range: credRange, withTemplate: "$1=<redacted>")
        return text
    }

    private static let urlRegex: NSRegularExpression = {
        do { return try NSRegularExpression(pattern: #"(?i)\b(?:https?|rtsp|rtmp|file)://[^\s'"\)\]\},>]+"#) }
        catch { fatalError("Invalid URL redaction expression: \(error)") }
    }()
    private static let credRegex: NSRegularExpression = {
        do { return try NSRegularExpression(pattern: #"(?i)\b(authorization|proxy-authorization|set-cookie|cookie|x-auth-token|access_token|token|sig|signature|key|cenc_decryption_keys|decryption_keys|decryption_key)\s*[:=]\s*[^\s,;\r\n]+"#) }
        catch { fatalError("Invalid credential redaction expression: \(error)") }
    }()
}

private final class AetherSessionCleanupBox: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: AetherEngine?
    private var cancelled = false
    private var registeredSecrets: [String] = []
    private var displayLayerReadyObserver: NSObjectProtocol?

    init(engine: AetherEngine) {
        self.engine = engine
    }

    func markCancelled() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    func registerSecrets(_ secrets: [String]) {
        let unique = Array(Set(secrets.filter { !$0.isEmpty }))
        lock.lock()
        defer { lock.unlock() }
        for secret in unique where !registeredSecrets.contains(secret) {
            EngineLog.registerSecret(secret)
            registeredSecrets.append(secret)
        }
    }

    func unregisterAllSecrets() {
        lock.lock()
        let secrets = registeredSecrets
        registeredSecrets.removeAll()
        lock.unlock()
        for secret in secrets { EngineLog.unregisterSecret(secret) }
    }

    func setDisplayLayerReadyObserver(_ observer: NSObjectProtocol?) {
        lock.lock()
        displayLayerReadyObserver = observer
        lock.unlock()
    }

    func takeDisplayLayerReadyObserver() -> NSObjectProtocol? {
        lock.lock()
        defer { lock.unlock() }
        let observer = displayLayerReadyObserver
        displayLayerReadyObserver = nil
        return observer
    }

    func clear() {
        lock.lock()
        cancelled = true
        engine = nil
        let observer = displayLayerReadyObserver
        displayLayerReadyObserver = nil
        lock.unlock()
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func takeUndrainedEngineForDeinit() -> AetherEngine? {
        lock.lock()
        defer { lock.unlock() }
        guard let engine else { return nil }
        cancelled = true
        self.engine = nil
        return engine
    }
}
#if os(iOS)
@MainActor private final class DisplayLinkProxy: NSObject { weak var owner: AetherVideoSession?; init(owner: AetherVideoSession) { self.owner = owner }; @objc func tick() { owner?.handleDisplayTick() } }
#endif

/// The dynamic-library boundary owns Aether's FFmpeg symbols. No upstream type
/// or network credential crosses into the application's playback coordinator.
@MainActor
public final class AetherVideoSession {
    public typealias LogHandler = @Sendable (_ category: String, _ message: String) -> Void

    /// Installs or clears the redacted Aether log sink used in --debug mode.
    public nonisolated static func setLogHandler(_ handler: LogHandler?) {
        AetherLogSinkBox.shared.set(handler)
    }

    private let engine: AetherEngine
    private nonisolated let cleanupBox: AetherSessionCleanupBox
    private let view = AetherPlayerView(frame: .zero)
    private var subscriptions = Set<AnyCancellable>()
    private var preparation: Task<Void, Error>?
    private var trackRefreshTask: Task<Void, Never>?
    private var backgroundSuspended = false
    private var backgroundAudioOnly = false
    private var backgroundAudioReady = false
    private var needsForegroundVideoResync = false
    private var seekOperation: Task<Double, Error>?
    private var renderings: [UUID: Task<Void, Error>] = [:]
    private var closing: Task<Void, Never>?
    #if os(iOS)
    nonisolated(unsafe) private var displayLink: CADisplayLink?
    nonisolated(unsafe) private var backgroundProgressTimer: Timer?
    nonisolated(unsafe) private var displayLayerReadyObserver: NSObjectProtocol?
    private var displayLinkProxy: DisplayLinkProxy?
    #else
    nonisolated(unsafe) private var progressTimer: Timer?
    nonisolated(unsafe) private var displayLayerReadyObserver: NSObjectProtocol?
    #endif
    private var lastProgressEmitUptime: TimeInterval = 0
    private var confirmedPosition: Double = 0
    private var cancelled = false
    private var committed = false
    private var presented = false
    private var failure: AetherVideoFailure?
    private var lastLayer: ObjectIdentifier?
    private var layerReadyObservation: NSKeyValueObservation?
    private var lastRate: Float = 0
    private var desiredGravity: AVLayerVideoGravity = .resizeAspect
    private var precedingDisplayedSurfaceID: IOSurfaceID?
    private var activeSeekState: ActiveSeekOutcome = .none
    private var firstFrameWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    private enum ActiveSeekOutcome {
        case none
        case inFlight
        case landed
        case failed
    }

    public var onFailure: (@MainActor (AetherVideoFailure) -> Void)?
    public var onProgress: (@MainActor (Double) -> Void)?
    public var onTransportRate: (@MainActor (Float) -> Void)?
    public var onPlaybackIntent: (@MainActor (Bool) -> Void)?
    public var onEnd: (@MainActor () -> Void)?
    public var onDisplayLayerChanged: (() -> Void)?

    nonisolated deinit {
        #if os(iOS)
        displayLink?.invalidate()
        backgroundProgressTimer?.invalidate()
        #else
        progressTimer?.invalidate()
        #endif
        if let observer = cleanupBox.takeDisplayLayerReadyObserver() {
            NotificationCenter.default.removeObserver(observer)
        }
        displayLayerReadyObserver = nil
        if let engine = cleanupBox.takeUndrainedEngineForDeinit() {
            let box = cleanupBox
            Task { @MainActor in
                await engine.stopAndDrain()
                box.unregisterAllSecrets()
            }
        } else {
            cleanupBox.unregisterAllSecrets()
        }
    }

    public var position: Double {
        if activeSeekState == .inFlight { return confirmedPosition }
        let value = engine.currentTime
        guard value.isFinite else { return confirmedPosition }
        confirmedPosition = max(0, value)
        return confirmedPosition
    }
    public var duration: Double? {
        engine.duration.isFinite && engine.duration > 0 ? engine.duration : nil
    }
    public var bufferedPosition: Double {
        let value = engine.bufferedPosition
        return value.isFinite ? max(0, value) : 0
    }
    public var isBuffering: Bool { !cancelled && engine.isBuffering }
    public var videoSize: CGSize {
        let w = Int(engine.sourceVideoWidth), h = Int(engine.sourceVideoHeight)
        return w > 0 && h > 0 ? CGSize(width: w, height: h) : .zero
    }
    public var videoFPS: Double {
        guard let v = engine.sourceVideoFrameRate, v.isFinite, v > 0 else { return 0 }
        return v
    }
    public var seekable: Bool {
        !cancelled && failure == nil && engine.canSeek
    }
    public var chapters: [AetherVideoChapter] {
        engine.mediaChapters.compactMap {
            let end = $0.startSeconds + $0.durationSeconds
            guard $0.startSeconds.isFinite, $0.startSeconds >= 0, end.isFinite, end > $0.startSeconds else { return nil }
            return AetherVideoChapter(title: $0.name, start: $0.startSeconds, end: end)
        }
    }
    public var audioTracks: [AetherVideoTrack] {
        let active = engine.activeAudioTrackIndex
        return engine.audioTracks.map {
            AetherVideoTrack(id: $0.id, kind: .audio, name: $0.name, codec: $0.codec,
                             language: $0.language, isEnabled: active == $0.id)
        }
    }
    public var subtitleTracks: [AetherVideoTrack] {
        let active = engine.activeSubtitleTrackIndex
        return engine.subtitleTracks.map {
            AetherVideoTrack(id: $0.id, kind: .subtitle, name: $0.name, codec: $0.codec,
                             language: $0.language, isEnabled: active == $0.id)
        }
    }
    public var diagnostics: AetherVideoDiagnostics {
        let format = engine.sourceVideoFormat != .sdr ? engine.sourceVideoFormat : engine.videoFormat
        return AetherVideoDiagnostics(
            videoFormat: String(describing: format),
            dolbyVisionProfile: engine.sourceDVProfile,
            bufferedSeconds: max(0, bufferedPosition - position),
            isBuffering: isBuffering,
            hardwareDecoding: nil,
            displayFPS: 0,
            videoPixelFormat: nil,
            pipeline: playerLayer != nil ? "aether-native" : "aether-software",
            droppedFrames: 0,
            avSyncDiffSeconds: 0
        )
    }
    public var volume: Float {
        get { engine.volume }
        set { engine.volume = newValue.isFinite ? min(1, max(0, newValue)) : 0 }
    }
    public var rate: Float { cancelled || !committed ? 0 : engine.outputRate }
    public var playerLayer: AVPlayerLayer? { engine.nativePlayerLayer }
    public var displayLayer: AVSampleBufferDisplayLayer? { engine.softwarePiPSource?.layer }
    public var presentationViewObject: AnyObject { view }
    #if os(iOS)
    public var presentationView: UIView { view }
    #else
    public var presentationView: NSView { view }
    #endif

    public init() throws {
        let created = try AetherEngine(hostManagedLifecycle: true)
        engine = created
        cleanupBox = AetherSessionCleanupBox(engine: created)
        engine.ownsAudioNowPlaying = false
        engine.ownsVideoNowPlayingSession = false
        engine.ownsVideoNowPlayingCommands = false
        engine.ownsSoftwareNowPlaying = false
        engine.rendererAudioSessionActivationEnabled = false
        engine.deactivatesAudioSessionOnStop = false
        engine.backgroundPlaybackEnabled = false
        engine.retainsVideoPipelineWhenBackgrounded = true
        engine.volume = 0
        engine.bind(view: view)
        engine.onExternalPlaybackIntent = { [weak self] playing in
            guard let self, self.committed, !self.cancelled else { return }
            self.onPlaybackIntent?(playing)
        }
        engine.$state.sink { [weak self] state in
            guard let self, !self.cancelled else { return }
            self.notifyLayer()
            self.publishRateIfChanged()
            if case .error = state {
                let error = Self.classify(info: self.engine.errorInfo)
                self.failure = error
                self.wakeFirstFrameWaiters()
                if self.committed { self.onFailure?(error) }
            } else if state == .ended {
                if self.committed {
                    self.stopProgressLoop()
                    self.onEnd?()
                }
                self.wakeFirstFrameWaiters()
            } else if state == .playing {
                if self.committed { self.startProgressLoop() }
                self.wakeFirstFrameWaiters()
            } else if state == .paused {
                self.stopProgressLoop()
                self.wakeFirstFrameWaiters()
            }
        }.store(in: &subscriptions)
        engine.$activeAudioTrackIndex.dropFirst().sink { [weak self] _ in
            guard let self, !self.cancelled else { return }
            self.scheduleTrackSnapshotEmit()
        }.store(in: &subscriptions)
        engine.$activeSubtitleTrackIndex.dropFirst().sink { [weak self] _ in
            guard let self, !self.cancelled else { return }
            self.scheduleTrackSnapshotEmit()
        }.store(in: &subscriptions)
        engine.$subtitleTracks.dropFirst().sink { [weak self] _ in
            guard let self, !self.cancelled else { return }
            self.scheduleTrackSnapshotEmit()
        }.store(in: &subscriptions)
        engine.$audioTracks.dropFirst().sink { [weak self] _ in
            guard let self, !self.cancelled else { return }
            self.wakeFirstFrameWaiters()
            self.scheduleTrackSnapshotEmit()
        }.store(in: &subscriptions)
        engine.$isBuffering.sink { [weak self] _ in
            guard let self, !self.cancelled else { return }
            self.publishRateIfChanged()
        }.store(in: &subscriptions)
        engine.$hasFirstFrameReadyForDisplay.sink { [weak self] ready in
            guard let self, !self.cancelled, ready else { return }
            self.notifyLayer()
            self.wakeFirstFrameWaiters()
        }.store(in: &subscriptions)
        engine.$isSessionReady.sink { [weak self] ready in
            guard let self, !self.cancelled, ready else { return }
            self.notifyLayer()
            self.wakeFirstFrameWaiters()
        }.store(in: &subscriptions)
        engine.$isSeeking.sink { [weak self] seeking in
            guard let self, !self.cancelled, !seeking else { return }
            self.wakeFirstFrameWaiters()
        }.store(in: &subscriptions)
        engine.seekEvents.sink { [weak self] event in
            guard let self, !self.cancelled, event.origin != .nativeScrub else { return }
            switch event.outcome {
            case .landed:
                self.activeSeekState = .landed
                self.wakeFirstFrameWaiters()
            case .stalled, .rejected:
                self.activeSeekState = .failed
                self.wakeFirstFrameWaiters()
            case .began, .superseded:
                break
            }
        }.store(in: &subscriptions)
    }

    public func prepare(url: URL, format: String?, clearKeys: [String: Data],
                        position: Double, headers: [String: String]) async throws {
        try check()
        confirmedPosition = max(0, position)
        var options = LoadOptions()
        if !clearKeys.isEmpty {
            let keysString = clearKeys.sorted { $0.key < $1.key }.map { kid, key in
                kid + "=" + key.map { String(format: "%02x", $0) }.joined()
            }.joined(separator: ":")
            let keySecrets = clearKeys.values.map { $0.map { String(format: "%02x", $0) }.joined() }
            cleanupBox.registerSecrets(keySecrets + [keysString])
            options.decryptionKeys = keysString
        }
        options.autoplay = false
        options.httpHeaders = headers
        options.displayCriteriaOwner = .host
        // Prefer Aether's loopback pipeline when supported; if Aether reroutes standard HLS onto
        // NativeAVPlayerHost, runtime-host.patch keeps AVURLAssetHTTPCookiesKey empty and all
        // Aether URLSessions cookie-isolated.
        options.nativeRemoteHLS = false
        let engine = engine
        let task = Task<Void, Error> {
            do {
                _ = try await engine.load(url: url, startPosition: position, options: options)
            } catch {
                if error is CancellationError || Task.isCancelled { throw AetherVideoFailure.cancelled }
                if AetherEngine.mediaCapabilityUnsupported(error) { throw AetherVideoFailure.unsupportedFormat }
                throw Self.classify(info: engine.errorInfo)
            }
        }
        let deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            task.cancel()
            await MainActor.run { [weak self] in
                guard let self, !self.cancelled else { return }
                self.failure = .timedOut
                self.engine.stop()
            }
        }
        preparation = task
        defer {
            deadline.cancel()
            preparation = nil
        }
        try await withTaskCancellationHandler {
            do {
                try await task.value
            } catch {
                if failure == .timedOut { throw AetherVideoFailure.timedOut }
                if cancelled || Task.isCancelled { throw AetherVideoFailure.cancelled }
                throw error
            }
            try check()
            guard playerLayer != nil || displayLayer != nil else { throw AetherVideoFailure.unsupportedFormat }
            engine.pause()
            engine.videoGravity = desiredGravity
            notifyLayer()
        } onCancel: {
            deadline.cancel()
            task.cancel()
            Task { @MainActor [weak self] in self?.cancel() }
        }
    }

    public func align(to position: Double) async throws {
        try check()
        if !seekable {
            try await renderFirstVideoFrame()
            return
        }
        _ = try await seek(to: position)
    }

    public func renderFirstVideoFrame() async throws {
        if backgroundAudioOnly {
            try await waitForBackgroundAudioReady()
            return
        }
        do {
            try await waitForPresentedFrame(requireNewSurface: precedingDisplayedSurfaceID != nil)
        } catch {
            if backgroundAudioOnly {
                try await waitForBackgroundAudioReady()
                return
            }
            throw error
        }
    }

    private func waitForBackgroundAudioReady() async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while true {
            try check()
            if case .error = engine.state { throw Self.classify(info: engine.errorInfo) }
            if engine.state == .ended { throw AetherVideoFailure.outputFailed }
            if engine.isSessionReady, !engine.audioTracks.isEmpty {
                backgroundAudioReady = true
                needsForegroundVideoResync = true
                return
            }
            guard ContinuousClock.now < deadline else { throw AetherVideoFailure.timedOut }
            await waitForFirstFrameSignal(requireNewSurface: false, waitForBackgroundAudioReady: true, until: deadline)
        }
    }

    private func tryCompletePresentedFrame(requireNewSurface: Bool) -> Bool {
        guard engine.isSessionReady else { return false }
        if let image = displayedPixelBuffer(),
           CVPixelBufferGetWidth(image) > 0, CVPixelBufferGetHeight(image) > 0,
           engine.hasFirstFrameReadyForDisplay {
            let currentID = Self.surfaceID(of: image)
            let surfaceChanged: Bool
            if !requireNewSurface {
                surfaceChanged = true
            } else if activeSeekState == .landed {
                surfaceChanged = true
            } else if let prevID = precedingDisplayedSurfaceID, let curID = currentID {
                surfaceChanged = (prevID != curID)
            } else {
                surfaceChanged = (precedingDisplayedSurfaceID == nil)
            }
            if surfaceChanged {
                presented = true
                engine.videoGravity = desiredGravity
                notifyLayer()
                return true
            }
        } else if let layer = playerLayer, displayLayer == nil,
                  layer.isReadyForDisplay,
                  (!requireNewSurface || (activeSeekState == .landed && !engine.isSeeking)) {
            presented = true
            engine.videoGravity = desiredGravity
            notifyLayer()
            return true
        } else if let layer = displayLayer,
                  layer.status != .failed,
                  layer.isReadyForDisplay,
                  engine.hasFirstFrameReadyForDisplay,
                  (!requireNewSurface || (activeSeekState == .landed && !engine.isSeeking)) {
            presented = true
            engine.videoGravity = desiredGravity
            notifyLayer()
            return true
        }
        return false
    }

    private func waitForPresentedFrame(requireNewSurface: Bool) async throws {
        try check()
        if presented { return }
        let task = Task { [self] in
            defer { self.precedingDisplayedSurfaceID = nil }
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while true {
                try check()
                if case .error = engine.state {
                    throw Self.classify(info: engine.errorInfo)
                }
                if activeSeekState == .failed {
                    throw AetherVideoFailure.seekFailed
                }
                if backgroundAudioOnly {
                    try await waitForBackgroundAudioReady()
                    return
                }
                if tryCompletePresentedFrame(requireNewSurface: requireNewSurface) {
                    return
                }
                guard ContinuousClock.now < deadline else { throw AetherVideoFailure.timedOut }
                await waitForFirstFrameSignal(requireNewSurface: requireNewSurface, until: deadline)
            }
        }
        let renderingID = UUID()
        renderings[renderingID] = task
        defer { renderings[renderingID] = nil }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
            Task { @MainActor [weak self] in
                self?.precedingDisplayedSurfaceID = nil
                self?.wakeFirstFrameWaiters()
            }
        }
        try check()
    }

    private func waitForFirstFrameSignal(requireNewSurface: Bool, waitForBackgroundAudioReady: Bool = false, until deadline: ContinuousClock.Instant) async {
        let token = UUID()
        let timeoutTask = Task { @MainActor [weak self] in
            let remaining = ContinuousClock.now.duration(to: deadline)
            if remaining > .zero {
                try? await Task.sleep(for: remaining)
            }
            guard let self, let cont = self.firstFrameWaiters.removeValue(forKey: token) else { return }
            cont.resume()
        }
        defer { timeoutTask.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if self.cancelled || self.failure != nil || self.activeSeekState == .failed
                    || (waitForBackgroundAudioReady
                        ? self.engine.isSessionReady && !self.engine.audioTracks.isEmpty
                        : self.tryCompletePresentedFrame(requireNewSurface: requireNewSurface)) {
                    continuation.resume()
                } else {
                    self.firstFrameWaiters[token] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let cont = self.firstFrameWaiters.removeValue(forKey: token) else { return }
                cont.resume()
            }
        }
    }

    private func wakeFirstFrameWaiters() {
        let waiters = firstFrameWaiters
        firstFrameWaiters.removeAll()
        for cont in waiters.values {
            cont.resume()
        }
    }

    public func validateForCommit() throws {
        try check()
        guard (presented || backgroundAudioReady), engine.isSessionReady else { throw AetherVideoFailure.outputFailed }
    }

    public func commit(rate: Float, volume: Float) {
        guard !cancelled, presented || backgroundAudioReady, failure == nil else { return }
        committed = true
        self.volume = volume
        engine.videoGravity = desiredGravity
        notifyLayer()
        try? setRate(rate)
        if rate > 0 { startProgressLoop() }
    }

    public func setBackgroundAudioOnly(_ enabled: Bool) {
        guard backgroundAudioOnly != enabled else { return }
        backgroundAudioOnly = enabled
        if enabled {
            needsForegroundVideoResync = true
            stopProgressLoop()
            engine.setHostBackgroundAudioOnly(true)
            if committed, !cancelled, !backgroundSuspended, rate > 0 { startProgressLoop() }
        } else {
            stopProgressLoop()
            engine.setHostBackgroundAudioOnly(false)
            needsForegroundVideoResync = false
            notifyLayer()
            if committed, !cancelled, !backgroundSuspended,
               engine.state == .playing || rate > 0 {
                startProgressLoop()
            }
        }
        wakeFirstFrameWaiters()
    }

    public func setBackgroundSuspended(_ suspended: Bool) {
        backgroundSuspended = suspended
        guard suspended else { return }
        stopProgressLoop()
        #if os(iOS)
        backgroundProgressTimer?.invalidate()
        backgroundProgressTimer = nil
        #endif
        seekOperation?.cancel()
        renderings.values.forEach { $0.cancel() }
        wakeFirstFrameWaiters()
        engine.pause()
    }

    public func setRate(_ rate: Float) throws {
        guard !cancelled, !backgroundSuspended, committed else { return }
        guard rate.isFinite else { throw AetherVideoFailure.outputFailed }
        if rate <= 0 {
            engine.pause()
            stopProgressLoop()
        } else {
            guard (0.5...2.0).contains(rate) else { throw AetherVideoFailure.outputFailed }
            if engine.state == .playing {
                engine.setRate(rate)
            } else {
                engine.play()
                if rate != 1 { engine.setRate(rate) }
            }
            startProgressLoop()
        }
        publishRateIfChanged()
    }

    public func seek(to position: Double) async throws -> Double {
        try check()
        guard seekable, position.isFinite, position >= 0 else { throw AetherVideoFailure.seekFailed }
        let previous = seekOperation
        previous?.cancel()
        renderings.values.forEach { $0.cancel() }
        let previousConfirmed = confirmedPosition
        presented = false
        let operation = Task<Double, Error> { [self] in
            if let previous { _ = await previous.result }
            try check()
            precedingDisplayedSurfaceID = displayedPixelBuffer().flatMap(Self.surfaceID(of:))
            activeSeekState = .inFlight
            if !backgroundAudioOnly {
                displayLayer?.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
            }
            await engine.seek(to: position, exact: true)
            if case .error = engine.state {
                precedingDisplayedSurfaceID = nil
                activeSeekState = .none
                confirmedPosition = previousConfirmed
                throw AetherVideoFailure.seekFailed
            }
            if activeSeekState == .failed {
                precedingDisplayedSurfaceID = nil
                activeSeekState = .none
                confirmedPosition = previousConfirmed
                throw AetherVideoFailure.seekFailed
            }
            try check()
            if !committed { engine.pause() }
            if backgroundAudioOnly {
                backgroundAudioReady = true
                needsForegroundVideoResync = true
                activeSeekState = .none
                let landed = self.position
                confirmedPosition = landed
                return landed
            }
            try await waitForPresentedFrame(requireNewSurface: true)
            activeSeekState = .none
            let landed = self.position
            confirmedPosition = landed
            return landed
        }
        seekOperation = operation
        defer { seekOperation = nil }
        do {
            return try await withTaskCancellationHandler {
                try await operation.value
            } onCancel: {
                operation.cancel()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.precedingDisplayedSurfaceID = nil
                    self.activeSeekState = .none
                    self.confirmedPosition = previousConfirmed
                    self.renderings.values.forEach { $0.cancel() }
                    self.wakeFirstFrameWaiters()
                }
            }
        } catch {
            confirmedPosition = previousConfirmed
            engine.pause()
            publishRateIfChanged()
            throw error
        }
    }

    public func selectAudioTrack(id: Int) throws {
        try check()
        guard engine.audioTracks.contains(where: { $0.id == id }) else {
            throw AetherVideoFailure.outputFailed
        }
        engine.selectAudioTrack(index: id)
    }

    public func selectSubtitleTrack(id: Int?) throws {
        try check()
        guard let id else {
            engine.clearSubtitle()
            return
        }
        guard engine.subtitleTracks.contains(where: { $0.id == id }) else {
            throw AetherVideoFailure.outputFailed
        }
        engine.selectSubtitleTrack(index: id)
    }

    public func setVideoGravity(_ gravity: AVLayerVideoGravity) {
        desiredGravity = gravity
        engine.videoGravity = gravity
    }

    public func setPictureInPictureActive(_ active: Bool) {
        engine.pictureInPictureActive = active
    }

    private func startProgressLoop() {
        #if os(iOS)
        guard !cancelled, committed else { return }
        if backgroundAudioOnly {
            guard backgroundProgressTimer == nil else { return }
            let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.emitProgressIfDue() }
            }
            timer.tolerance = 0.5
            backgroundProgressTimer = timer
            RunLoop.main.add(timer, forMode: .common)
            return
        }
        guard displayLink == nil else { return }
        let proxy = DisplayLinkProxy(owner: self); displayLinkProxy = proxy
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 4, maximum: 8, preferred: 4)
        link.add(to: .main, forMode: .common)
        displayLink = link
        #else
        guard progressTimer == nil, !cancelled, committed else { return }
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.emitProgressIfDue() }
        }
        #endif
    }

    private func stopProgressLoop() {
        #if os(iOS)
        backgroundProgressTimer?.invalidate()
        backgroundProgressTimer = nil
        displayLink?.invalidate()
        displayLink = nil
        displayLinkProxy = nil
        #else
        progressTimer?.invalidate()
        progressTimer = nil
        #endif
    }

    #if os(iOS)
    @objc fileprivate func handleDisplayTick() {
        emitProgressIfDue()
    }
    #endif

    private func emitProgressIfDue() {
        guard !cancelled, !backgroundSuspended, committed else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastProgressEmitUptime >= 0.25 else { return }
        lastProgressEmitUptime = now
        publishRateIfChanged()
        onProgress?(position)
    }

    private func publishRateIfChanged() {
        guard committed, !cancelled else { return }
        let current = rate
        if lastRate != current {
            lastRate = current
            onTransportRate?(current)
        }
    }

    private func notifyLayer() {
        let layer: CALayer? = playerLayer ?? displayLayer
        let identity = layer.map(ObjectIdentifier.init)
        if identity != lastLayer {
            lastLayer = identity
            layerReadyObservation?.invalidate()
            layerReadyObservation = playerLayer?.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
                guard layer.isReadyForDisplay else { return }
                Task { @MainActor [weak self] in self?.wakeFirstFrameWaiters() }
            }
            if let observer = displayLayerReadyObserver {
                NotificationCenter.default.removeObserver(observer)
                displayLayerReadyObserver = nil
                cleanupBox.setDisplayLayerReadyObserver(nil)
            }
            if let displayLayer {
                let observer = NotificationCenter.default.addObserver(
                    forName: .AVSampleBufferDisplayLayerReadyForDisplayDidChange,
                    object: displayLayer,
                    queue: .main
                ) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, !self.cancelled, self.displayLayer?.isReadyForDisplay == true else { return }
                        self.wakeFirstFrameWaiters()
                    }
                }
                displayLayerReadyObserver = observer
                cleanupBox.setDisplayLayerReadyObserver(observer)
            }
            engine.videoGravity = desiredGravity
            onDisplayLayerChanged?()
            wakeFirstFrameWaiters()
        }
    }

    public func cancel() {
        guard !cancelled else { return }
        cancelled = true
        committed = false
        trackRefreshTask?.cancel()
        trackRefreshTask = nil
        cleanupBox.markCancelled()
        preparation?.cancel()
        seekOperation?.cancel()
        stopProgressLoop()
        layerReadyObservation?.invalidate()
        layerReadyObservation = nil
        if let observer = displayLayerReadyObserver {
            NotificationCenter.default.removeObserver(observer)
            displayLayerReadyObserver = nil
            cleanupBox.setDisplayLayerReadyObserver(nil)
        }
        renderings.values.forEach { $0.cancel() }
        wakeFirstFrameWaiters()
        precedingDisplayedSurfaceID = nil
        activeSeekState = .none
        engine.pause()
        engine.stop()
    }

    public func close() async {
        if let closing { await closing.value; return }
        let preparation = preparation, seekOperation = seekOperation, renderings = Array(renderings.values)
        cancel()
        let task = Task { [self] in
            _ = await preparation?.result
            _ = await seekOperation?.result
            for rendering in renderings { _ = await rendering.result }
            await engine.stopAndDrain()
            cleanupBox.clear()
            displayLayerReadyObserver = nil
            cleanupBox.unregisterAllSecrets()
            engine.unbind(view: view)
            view.removeFromSuperview()
            subscriptions.removeAll()
            layerReadyObservation?.invalidate()
            layerReadyObservation = nil
            onFailure = nil; onProgress = nil; onTransportRate = nil; onEnd = nil
            engine.onExternalPlaybackIntent = nil; onPlaybackIntent = nil
            precedingDisplayedSurfaceID = nil
            onDisplayLayerChanged = nil
        }
        closing = task
        await task.value
    }

    private func scheduleTrackSnapshotEmit() {
        guard committed, !cancelled, trackRefreshTask == nil else { return }
        trackRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            self.trackRefreshTask = nil
            guard self.committed, !self.cancelled else { return }
            self.onProgress?(self.position)
        }
    }

    private func check() throws {
        if backgroundSuspended { throw AetherVideoFailure.cancelled }
        if cancelled || Task.isCancelled { throw AetherVideoFailure.cancelled }
        if let failure { throw failure }
    }

    public func displayedPixelBuffer() -> CVPixelBuffer? {
        if let layer = playerLayer { return layer.displayedPixelBuffer() }
        return displayLayer?.sampleBufferRenderer.displayedPixelBuffer()
    }

    private static func surfaceID(of buffer: CVPixelBuffer) -> IOSurfaceID? {
        guard let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue() else { return nil }
        let id = IOSurfaceGetID(surface)
        return id != 0 ? id : nil
    }

    private static func classify(info: PlaybackErrorInfo?) -> AetherVideoFailure {
        switch info?.kind {
        case .hlsFormatUnsupported, .dolbyVisionRequiresHardware, .demuxedAudioLiveUnsupported,
             .audioBridgeProducedNoOutput: return .unsupportedFormat
        case .softwarePipelineFailed, .nativeItemFailed: return .outputFailed
        default: return .inputFailed
        }
    }
}
