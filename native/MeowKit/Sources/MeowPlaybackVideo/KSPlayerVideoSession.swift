import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import KSPlayer
import MeowContracts
import MeowPlayback
#if os(iOS)
import UIKit
#else
import AppKit
#endif

#if os(iOS)
@MainActor
private final class DisplayLinkProxy: NSObject {
    weak var owner: KSPlayerVideoSession?
    init(owner: KSPlayerVideoSession) { self.owner = owner }
    @objc func tick() { owner?.handleDisplayTick() }
}

@MainActor
private final class KSPlayerContainerView: UIView {
    private let videoHost = UIView()
    private let subtitleImageView = UIImageView()
    private let subtitleLabel = UILabel()
    private weak var playerView: UIView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        videoHost.backgroundColor = .clear
        addSubview(videoHost)

        subtitleImageView.contentMode = .scaleAspectFit
        subtitleImageView.isUserInteractionEnabled = false
        subtitleImageView.isHidden = true
        addSubview(subtitleImageView)

        subtitleLabel.numberOfLines = 0
        subtitleLabel.textAlignment = .center
        subtitleLabel.isUserInteractionEnabled = false
        subtitleLabel.isHidden = true
        subtitleLabel.layer.shadowColor = UIColor.black.cgColor
        subtitleLabel.layer.shadowOffset = CGSize(width: 0, height: 1)
        subtitleLabel.layer.shadowOpacity = 0.85
        subtitleLabel.layer.shadowRadius = 2
        addSubview(subtitleLabel)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        videoHost.frame = bounds
        playerView?.frame = videoHost.bounds
        subtitleImageView.frame = bounds
        let horizontalInset: CGFloat = 24
        let bottomInset: CGFloat = 28
        let maxWidth = max(0, bounds.width - horizontalInset * 2)
        let fitting = subtitleLabel.sizeThatFits(CGSize(width: maxWidth, height: bounds.height * 0.4))
        let labelHeight = min(fitting.height, bounds.height * 0.4)
        subtitleLabel.frame = CGRect(
            x: horizontalInset,
            y: max(0, bounds.height - bottomInset - labelHeight),
            width: maxWidth,
            height: labelHeight
        )
    }

    func install(playerView: UIView) {
        self.playerView?.removeFromSuperview()
        self.playerView = playerView
        playerView.frame = videoHost.bounds
        playerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        videoHost.addSubview(playerView)
    }

    func renderSubtitle(parts: [SubtitlePart]) {
        guard !parts.isEmpty else {
            clearSubtitle()
            return
        }
        var firstImage: UIImage?
        let combined = NSMutableAttributedString()
        for part in parts {
            if firstImage == nil, let image = part.image {
                firstImage = image
            }
            if let text = part.text, text.length > 0 {
                if combined.length > 0 {
                    combined.append(NSAttributedString(string: "\n"))
                }
                combined.append(text)
            }
        }
        if let firstImage {
            subtitleImageView.image = firstImage
            subtitleImageView.isHidden = false
        } else {
            subtitleImageView.image = nil
            subtitleImageView.isHidden = true
        }
        if combined.length > 0 {
            subtitleLabel.attributedText = combined
            subtitleLabel.isHidden = false
        } else {
            subtitleLabel.attributedText = nil
            subtitleLabel.isHidden = true
        }
        setNeedsLayout()
    }

    func clearSubtitle() {
        subtitleImageView.image = nil
        subtitleImageView.isHidden = true
        subtitleLabel.attributedText = nil
        subtitleLabel.isHidden = true
    }
}
#else
@MainActor
private final class KSPlayerContainerView: NSView {
    private weak var playerView: NSView?
    override init(frame: CGRect) {
        super.init(frame: frame)
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func install(playerView: NSView) {
        self.playerView?.removeFromSuperview()
        self.playerView = playerView
        playerView.frame = bounds
        playerView.autoresizingMask = [.width, .height]
        addSubview(playerView)
    }
    func renderSubtitle(parts: [SubtitlePart]) {}
    func clearSubtitle() {}
}
#endif

/// Direct KSPlayer video session with native `AssParse` + bitmap `PGS` subtitle
/// container, explicit `0.5...8.0` rate validation, and Decision 4 seek failure
/// position holding (no `recoverFeeding()` retry).
@MainActor
public final class KSPlayerVideoSession: NSObject, PlaybackVideoDecoding, PlaybackVideoOutput, MediaPlayerDelegate {
    public let engine: PlaybackVideoEngine = .ksplayer
    public var output: any PlaybackVideoOutput { self }
    public var presentationViewObject: AnyObject { containerView }

    public var volume: Float {
        get { player?.playbackVolume ?? 0 }
        set { player?.playbackVolume = newValue.isFinite ? min(1, max(0, newValue)) : 0 }
    }
    public var rate: Float {
        guard !cancelled, committed, let player, player.isPlaying, player.loadState == .playable else { return 0 }
        return player.playbackRate
    }
    public func copyCurrentVideoFrame() -> CIImage? {
        guard let pixel = player?.videoOutput?.pixelBuffer else { return nil }
        if let buffer = pixel.cvPixelBuffer { return CIImage(cvPixelBuffer: buffer) }
        guard let image = pixel.cgImage() else { return nil }
        return CIImage(cgImage: image)
    }

    public var displayLayer: AVSampleBufferDisplayLayer? { player?.videoOutput?.displayLayer }
    public var playerLayer: AVPlayerLayer? { nil }
    public var onDisplayLayerChanged: (() -> Void)?

    public var chapters: [PlaybackVideoChapter] {
        guard let player else { return [] }
        return player.chapters.map { PlaybackVideoChapter(title: $0.title, start: $0.start, end: $0.end) }
    }
    public var tracks: [PlaybackVideoTrack] {
        guard let player else { return [] }
        let videoTracks = player.tracks(mediaType: .video).map {
            PlaybackVideoTrack(id: Int($0.trackID), kind: .video, name: $0.name, codec: $0.description,
                               language: $0.languageCode, isEnabled: $0.isEnabled)
        }
        let audioTracks = player.tracks(mediaType: .audio).map {
            PlaybackVideoTrack(id: Int($0.trackID), kind: .audio, name: $0.name, codec: $0.description,
                               language: $0.languageCode, isEnabled: $0.isEnabled)
        }
        let subtitleTracks = player.tracks(mediaType: .subtitle).map {
            PlaybackVideoTrack(id: Int($0.trackID), kind: .subtitle, name: $0.name, codec: $0.description,
                               language: $0.languageCode, isEnabled: $0.isEnabled)
        }
        return videoTracks + audioTracks + subtitleTracks
    }
    public var position: Double {
        guard !isSeeking, let value = player?.currentPlaybackTime, value.isFinite else {
            return confirmedPosition
        }
        confirmedPosition = max(0, value)
        return confirmedPosition
    }
    public var bufferedPosition: Double {
        guard let value = player?.playableTime, value.isFinite else { return confirmedPosition }
        return max(confirmedPosition, value)
    }
    public var isBuffering: Bool {
        guard !cancelled, let player, player.isPlaying, !isSeeking else { return false }
        return player.loadState == .loading
    }
    public var videoSize: CGSize {
        player?.naturalSize ?? .zero
    }
    public var videoFPS: Double {
        guard let player else { return 0 }
        let value = Double(player.nominalFrameRate)
        return value.isFinite && value > 0 ? value : 0
    }
    public var engineVersion: String { "KSPlayer · FFmpeg 8.1.2" }
    public var duration: Double? {
        guard let value = player?.duration, value.isFinite, value > 0 else { return nil }
        return value
    }
    public var seekable: Bool {
        guard !cancelled, failure == nil, let player, player.isReadyToPlay,
              let duration, duration > 0 else { return false }
        if options?.inputFormat == "hls" || options?.inputFormat == "dash" { return true }
        return player.seekable
    }
    public var diagnostics: PlaybackVideoDiagnostics? {
        guard let player else { return nil }
        let d = player.dynamicInfo
        let buffered = max(0, bufferedPosition - position)
        let videoTrack = player.tracks(mediaType: .video).first { $0.isEnabled } ?? player.tracks(mediaType: .video).first
        let format = videoTrack?.formatDescription
        let codecType = format?.codecType
        let isDolbyVision = videoTrack?.dovi != nil || codecType == kCMVideoCodecType_DolbyVisionHEVC || codecType == FourCharCode(0x64766865)
        let transfer = format?.transferFunction
        let isHLG = transfer == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String
        let isPQ = transfer == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String
        // 10-bit pixel depth alone does not imply HDR; require an HDR transfer
        // function or Dolby Vision metadata to avoid SDR false positives.
        return PlaybackVideoDiagnostics(
            droppedFrames: UInt64(d?.droppedVideoFrameCount ?? 0),
            avSyncDiffSeconds: d?.audioVideoSyncDiff ?? 0,
            hardwareDecoding: options?.hardwareDecode ?? true,
            isHDR: isDolbyVision || isPQ || isHLG,
            dolbyVision: isDolbyVision,
            videoFormat: videoTrack?.description,
            bufferedSeconds: buffered
        )
    }

    public var onFailure: (@MainActor (Error) -> Void)?
    public var onProgress: (@MainActor (Double) -> Void)?
    public var onTransportRate: (@MainActor (Float) -> Void)?
    public var onPlaybackIntent: (@MainActor (Bool) -> Void)?
    public var onEnd: (@MainActor () -> Void)?

    private let containerView = KSPlayerContainerView(frame: .zero)
    private var player: KSMEPlayer?
    private var options: KSOptions?
    private var activeSubtitleTrack: KSSubtitleProtocol?
    private var preparingContinuation: CheckedContinuation<Void, Error>?
    private var prepareDeadlineTask: Task<Void, Never>?
    private var seekContinuation: CheckedContinuation<Double, Error>?
    #if os(iOS)
    private var displayLink: CADisplayLink?
    private var displayLinkProxy: DisplayLinkProxy?
    #else
    private var progressTimer: Timer?
    #endif
    private var lastProgressEmitUptime: TimeInterval = 0
    private var confirmedPosition: Double = 0
    private var lastPublishedRate: Float = 0
    private var backgroundSuspended = false
    private var isSeeking = false
    private var committed = false
    private var hasPresentedFirstFrame = false
    private var cancelled = false
    private var failure: PlaybackVideoError?
    private var closingTask: Task<Void, Never>?

    public override init() {
        super.init()
    }

    nonisolated deinit {
        #if os(iOS)
        displayLink?.invalidate()
        #else
        progressTimer?.invalidate()
        #endif
    }

    public func setVideoGravity(_ gravity: AVLayerVideoGravity) {
        switch gravity {
        case .resizeAspect: player?.contentMode = .scaleAspectFit
        case .resizeAspectFill: player?.contentMode = .scaleAspectFill
        case .resize: player?.contentMode = .scaleToFill
        default: player?.contentMode = .scaleAspectFit
        }
    }

    public func setPictureInPictureActive(_ active: Bool) {
        // KSPlayer's displayLayer is managed by PlaybackVideoPictureInPicture.
    }

    public func prepare(
        url: URL,
        format: String?,
        clearKeys: [String: Data],
        position: Double,
        headers: [String: String]
    ) async throws {
        try check()
        guard player == nil else { throw PlaybackVideoError.inputFailed }
        confirmedPosition = max(0, position)

        let opts = KSOptions()
        self.options = opts
        opts.isAccurateSeek = true
        opts.inputFormat = format
        opts.maxBufferDuration = 20
        opts.startPlayTime = confirmedPosition
        let userAgent = headers.first { $0.key.lowercased() == "user-agent" }?.value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let userAgent, !userAgent.isEmpty {
            opts.userAgent = userAgent
            opts.formatContextOptions["user_agent"] = userAgent
        }
        let remainingHeaders = headers.filter { $0.key.lowercased() != "user-agent" }
        if !remainingHeaders.isEmpty { opts.appendHeader(remainingHeaders) }
        opts.formatContextOptions["rw_timeout"] = 15_000_000
        opts.formatContextOptions["tls_verify"] = 1
        opts.formatContextOptions["err_detect"] = "crccheck"
        opts.decoderOptions["err_detect"] = "crccheck"
        opts.formatContextOptions["reconnect"] = 1
        opts.formatContextOptions["reconnect_streamed"] = 1
        opts.formatContextOptions["reconnect_delay_max"] = 5
        opts.formatContextOptions["allowed_extensions"] = "ALL"
        opts.formatContextOptions["allowed_segment_extensions"] = "ALL"
        opts.formatContextOptions["extension_picky"] = 0
        if !clearKeys.isEmpty {
            let keys = clearKeys.sorted { $0.key < $1.key }.map {
                $0.key + "=" + $0.value.map { String(format: "%02x", $0) }.joined()
            }.joined(separator: ":")
            opts.formatContextOptions["cenc_decryption_keys"] = keys
            opts.formatContextOptions["decryption_keys"] = keys
        }

        let core = KSMEPlayer(url: url, options: opts)
        core.isMuted = true
        core.pause()
        core.delegate = self
        core.onDisplayLayerChanged = { [weak self] _ in
            self?.onDisplayLayerChanged?()
        }
        guard let view = core.view else {
            throw PlaybackVideoError.unsupportedFormat
        }
        self.player = core
        containerView.install(playerView: view)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                preparingContinuation = continuation
                prepareDeadlineTask = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    guard let self else { return }
                    self.finishPreparation(.failure(PlaybackVideoError.timedOut))
                    self.cancel()
                }
                core.prepareToPlay()
            }
            try check()
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel() }
        }
    }

    public func align(to position: Double) async throws {
        _ = try await seek(to: position)
    }

    public func renderFirstVideoFrame() async throws {
        try check()
        guard let player else { throw PlaybackVideoError.outputFailed }
        guard player.isReadyToPlay else { throw PlaybackVideoError.outputFailed }
        if hasPresentedFirstFrame { return }
        do {
            try await player.waitForFirstVideoFrame()
            try check()
            hasPresentedFirstFrame = true
        } catch is CancellationError {
            throw PlaybackVideoError.cancelled
        } catch let frameError as FrameOutputError {
            switch frameError {
            case .cancelled: throw PlaybackVideoError.cancelled
            case .finished: throw PlaybackVideoError.inputFailed
            case .failed: throw PlaybackVideoError.outputFailed
            case .timedOut: throw PlaybackVideoError.timedOut
            case .presentationUnavailable: throw PlaybackVideoError.outputFailed
            }
        }
    }

    public func validateForCommit() throws {
        try check()
        guard hasPresentedFirstFrame, player?.isReadyToPlay == true else {
            throw PlaybackVideoError.outputFailed
        }
    }

    public func commit(rate: Float, volume: Float) {
        guard !cancelled, hasPresentedFirstFrame, failure == nil, let player else { return }
        committed = true
        player.isMuted = false
        self.volume = volume
        refreshActiveSubtitleTrack()
        updateSubtitleOverlay()
        try? setRate(rate)
        startClockLoop()
    }


    public func setBackgroundSuspended(_ suspended: Bool) {
        backgroundSuspended = suspended
        (player?.view as? MetalPlayView)?.setBackgroundSuspended(suspended)
        guard suspended else { return }
        stopClockLoop()
        player?.cancelPendingFrame()
        player?.pause()
        if let continuation = seekContinuation {
            seekContinuation = nil
            continuation.resume(throwing: PlaybackVideoError.cancelled)
        }
    }

    public func setRate(_ rate: Float) throws {
        guard !cancelled, !backgroundSuspended, let player else { return }
        guard rate.isFinite else { throw PlaybackVideoError.invalidInput }
        if rate <= 0 {
            player.pause()
            stopClockLoop()
            publishRateIfChanged()
            return
        }
        guard (0.5...Float(engine.maximumRate)).contains(rate) else {
            throw PlaybackVideoError.invalidInput
        }
        player.playbackRate = rate
        if !player.isPlaying {
            player.play()
        }
        if committed { startClockLoop() }
        publishRateIfChanged()
    }

    public func seek(to position: Double) async throws -> Double {
        try check()
        guard seekable, position.isFinite, position >= 0, let player else {
            throw PlaybackVideoError.seekFailed
        }
        let previousConfirmed = confirmedPosition
        let wasPlaying = player.isPlaying
        let activeRate = player.playbackRate > 0 ? player.playbackRate : 1.0
        isSeeking = true
        if wasPlaying { player.pause() }

        do {
            let landed: Double = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    seekContinuation = continuation
                    player.seek(time: position) { [weak self] finished in
                        Task { @MainActor [weak self] in
                            guard let self, let cont = self.seekContinuation else { return }
                            self.seekContinuation = nil
                            if !finished || self.cancelled || self.failure != nil {
                                cont.resume(throwing: PlaybackVideoError.seekFailed)
                            } else {
                                let actual = player.currentPlaybackTime
                                cont.resume(returning: actual.isFinite ? max(0, actual) : position)
                            }
                        }
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    guard let self, let cont = self.seekContinuation else { return }
                    self.seekContinuation = nil
                    cont.resume(throwing: PlaybackVideoError.cancelled)
                }
            }
            isSeeking = false
            try check()
            confirmedPosition = landed
            if committed, wasPlaying {
                try? setRate(activeRate)
            } else if !wasPlaying {
                await player.presentCurrentFrameIfPaused()
            }
            updateSubtitleOverlay()
            return landed
        } catch {
            // Decision 4: preserve confirmedPosition and hold paused on seek failure/cancellation.
            isSeeking = false
            confirmedPosition = previousConfirmed
            player.pause()
            publishRateIfChanged()
            throw error
        }
    }

    public func selectTrack(_ id: Int, kind: PlaybackVideoTrack.Kind) async throws {
        try check()
        guard let player else { throw PlaybackVideoError.inputFailed }
        let mediaType: AVFoundation.AVMediaType
        switch kind {
        case .video: mediaType = .video
        case .audio: mediaType = .audio
        case .subtitle: mediaType = .subtitle
        }
        guard let track = player.tracks(mediaType: mediaType).first(where: { Int($0.trackID) == id }) else {
            throw PlaybackVideoError.unsupportedFormat
        }
        player.select(track: track)
        if kind == .subtitle {
            activeSubtitleTrack = track as? KSSubtitleProtocol
            updateSubtitleOverlay()
        }
    }

    public func disableSubtitle() throws {
        activeSubtitleTrack = nil
        if let player {
            for track in player.tracks(mediaType: .subtitle) {
                track.isEnabled = false
            }
        }
        containerView.clearSubtitle()
    }

    public func cancel() {
        guard !cancelled else { return }
        cancelled = true
        committed = false
        stopClockLoop()
        finishPreparation(.failure(PlaybackVideoError.cancelled))
        if let cont = seekContinuation {
            seekContinuation = nil
            cont.resume(throwing: PlaybackVideoError.cancelled)
        }
        player?.cancelPendingFrame()
        player?.pause()
    }

    public func close() async {
        if let closingTask {
            await closingTask.value
            return
        }
        cancel()
        let activePlayer = player
        let activeOptions = options
        player = nil
        options = nil
        activeSubtitleTrack = nil
        let task = Task { @MainActor [self] in
            // Scrub transient ClearKey material from local options before releasing.
            activeOptions?.formatContextOptions.removeValue(forKey: "cenc_decryption_keys")
            activeOptions?.formatContextOptions.removeValue(forKey: "decryption_keys")
            activePlayer?.onDisplayLayerChanged = nil
            activePlayer?.delegate = nil
            await activePlayer?.shutdownAndWait()
            containerView.clearSubtitle()
            containerView.removeFromSuperview()
            onDisplayLayerChanged = nil
            onFailure = nil
            onProgress = nil
            onTransportRate = nil
            onPlaybackIntent = nil
            onEnd = nil
        }
        closingTask = task
        await task.value
    }

    // MARK: - MediaPlayerDelegate

    public func readyToPlay(player: some MediaPlayerProtocol) {
        refreshActiveSubtitleTrack()
        finishPreparation(.success(()))
    }

    public func changeLoadState(player: some MediaPlayerProtocol) {
        publishRateIfChanged()
    }

    public func changeBuffering(player: some MediaPlayerProtocol, progress: Int) {
        publishRateIfChanged()
    }

    public func playBack(player: some MediaPlayerProtocol, loopCount: Int) {}

    public func finish(player: some MediaPlayerProtocol, error: Error?) {
        if let error {
            // Decision 4: if an upstream HTTP 403/416/disconnect occurs during post-commit seek,
            // hold confirmedPosition and fail only the seek rather than tearing down as open failure.
            if isSeeking, committed, let cont = seekContinuation {
                seekContinuation = nil
                isSeeking = false
                player.pause()
                cont.resume(throwing: PlaybackVideoError.seekFailed)
                return
            }
            let mapped = Self.classify(error)
            failure = mapped
            finishPreparation(.failure(mapped))
            stopClockLoop()
            if committed {
                onFailure?(mapped)
            }
        } else {
            stopClockLoop()
            if committed {
                onEnd?()
            }
        }
    }

    // MARK: - Clock & Subtitles

    private func startClockLoop() {
        #if os(iOS)
        guard displayLink == nil, !cancelled, committed else { return }
        let proxy = DisplayLinkProxy(owner: self)
        displayLinkProxy = proxy
        let link = CADisplayLink(target: proxy, selector: #selector(DisplayLinkProxy.tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 10, maximum: 30, preferred: 15)
        link.add(to: .main, forMode: .common)
        displayLink = link
        #else
        guard progressTimer == nil, !cancelled, committed else { return }
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleClockTick() }
        }
        #endif
    }

    private func stopClockLoop() {
        #if os(iOS)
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
        handleClockTick()
    }
    #endif

    private func handleClockTick() {
        guard !cancelled, !backgroundSuspended, committed else { return }
        updateSubtitleOverlay()
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastProgressEmitUptime >= 0.25 {
            lastProgressEmitUptime = now
            publishRateIfChanged()
            onProgress?(position)
        }
    }

    private func refreshActiveSubtitleTrack() {
        guard let player else {
            activeSubtitleTrack = nil
            return
        }
        activeSubtitleTrack = player.tracks(mediaType: .subtitle).first(where: { $0.isEnabled }) as? KSSubtitleProtocol
    }

    private func updateSubtitleOverlay() {
        guard let track = activeSubtitleTrack else {
            containerView.clearSubtitle()
            return
        }
        let time = player?.displayedVideoTime ?? position
        let parts = track.search(for: time)
        containerView.renderSubtitle(parts: parts)
    }

    private func publishRateIfChanged() {
        guard committed, !cancelled else { return }
        let current = rate
        if lastPublishedRate != current {
            lastPublishedRate = current
            onTransportRate?(current)
        }
    }

    private func finishPreparation(_ result: Result<Void, Error>) {
        prepareDeadlineTask?.cancel()
        prepareDeadlineTask = nil
        guard let continuation = preparingContinuation else { return }
        preparingContinuation = nil
        continuation.resume(with: result)
    }

    private func check() throws {
        if backgroundSuspended { throw PlaybackVideoError.cancelled }
        try Task.checkCancellation()
        if cancelled { throw PlaybackVideoError.cancelled }
        if let failure { throw failure }
    }

    private static func classify(_ error: Error) -> PlaybackVideoError {
        if error is CancellationError { return .cancelled }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            if ns.code == NSURLErrorTimedOut { return .timedOut }
            if [NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost,
                NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost].contains(ns.code) { return .inputFailed }
        }
        if ns.domain == AVFoundationErrorDomain {
            let formatErrors: Set<Int> = [
                AVError.Code.fileFormatNotRecognized.rawValue,
                AVError.Code.failedToParse.rawValue,
                AVError.Code.decodeFailed.rawValue
            ]
            if formatErrors.contains(ns.code) { return .unsupportedFormat }
        }
        if ns.domain == KSPlayerErrorDomain {
            let formatErrors: Set<Int> = [
                KSPlayerErrorCode.formatCreate.rawValue,
                KSPlayerErrorCode.formatFindStreamInfo.rawValue,
                KSPlayerErrorCode.codecContextCreate.rawValue,
                KSPlayerErrorCode.codecContextSetParam.rawValue,
                KSPlayerErrorCode.codecContextFindDecoder.rawValue,
                KSPlayerErrorCode.codesContextOpen.rawValue,
                KSPlayerErrorCode.codecVideoSendPacket.rawValue,
                KSPlayerErrorCode.codecAudioSendPacket.rawValue,
                KSPlayerErrorCode.codecVideoReceiveFrame.rawValue,
                KSPlayerErrorCode.codecAudioReceiveFrame.rawValue,
                KSPlayerErrorCode.videoTracksUnplayable.rawValue
            ]
            if formatErrors.contains(ns.code) { return .unsupportedFormat }
        }
        return .inputFailed
    }
}
