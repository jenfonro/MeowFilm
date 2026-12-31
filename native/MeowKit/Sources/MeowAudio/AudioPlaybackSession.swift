#if os(iOS) || os(macOS)
import Foundation
@preconcurrency import AVFoundation
import Synchronization
import MeowDebug

/// Off-main real-time audio playback session backed by a pre-allocated planar
/// float SPSC ring buffer and `AVAudioSourceNode` (zero locks, zero ARC, and
/// zero heap allocations on the CoreAudio render thread).
public actor AudioPlaybackSession {
    public enum StateEvent: Sendable {
        case prepared(AudioStreamInformation)
        case playing(rate: Float)
        case paused
        case ended(position: Double)
        case failed(Error)
        case configurationChanged
    }

    private struct WakeFlags: OptionSet {
        let rawValue: UInt
        static let refill = WakeFlags(rawValue: 1 << 0)
        static let ended = WakeFlags(rawValue: 1 << 1)
    }

    private static let sampleRate: Double = 48_000
    private static let ringCapacityFrames = 131_072 // ~2.73s @ 48 kHz (power of 2)
    private static let decodeChunkFrames = 4_096
    private static let lowWaterFrames = 32_768
    private static let highWaterFrames = 98_304
    private static let progressIntervalNanoseconds: UInt64 = 50_000_000

    public nonisolated let stateEvents: AsyncStream<StateEvent>
    public nonisolated let progressEvents: AsyncStream<Double>
    private let stateContinuation: AsyncStream<StateEvent>.Continuation
    private let progressContinuation: AsyncStream<Double>.Continuation

    public private(set) var information: AudioStreamInformation?
    public private(set) var confirmedPosition: Double = 0
    public private(set) var rate: Float = 0
    public private(set) var volume: Float = 1
    public private(set) var isPlaying = false

    private let decoder: AudioDecoder
    private let ring: PlanarAudioRingBuffer
    private let decodeLeft: UnsafeMutablePointer<Float>
    private let decodeRight: UnsafeMutablePointer<Float>
    private let wakeQueue = DispatchQueue(label: "meow.audio.session.wake", qos: .userInitiated)
    private let wakeSource: any DispatchSourceUserDataOr

    private var anchorPosition: Double = 0
    private var engine: AVAudioEngine?
    private var sourceNode: AVAudioSourceNode?
    private var timePitchNode: AVAudioUnitTimePitch?
    private var configObserver: NSObjectProtocol?

    private var decodeTask: Task<Void, Never>?
    private var activeSeekTask: Task<Double, Error>?
    private var seekResumeRate: Float?
    private var progressTask: Task<Void, Never>?
    private var isDecoding = false
    private var closed = false
    private var closing: Task<Void, Error>?
    private var failure: Error?

    public var hasOutput: Bool { engine != nil }
    public var isAtEnd: Bool { ring.isEOF && ring.availableReadFrames() == 0 }
    public var bufferedFrames: Int { ring.availableReadFrames() }
    public var bufferedSeconds: Double { Double(ring.availableReadFrames()) / Self.sampleRate }
    public var underrunCount: UInt64 { ring.underrunEventsCount }

    public var position: Double {
        let rendered = Double(ring.renderedFramesCount) / Self.sampleRate
        let computed = anchorPosition + rendered
        if let duration = information?.duration, duration.isFinite, duration > 0 {
            return min(computed, duration)
        }
        return computed
    }

    public init(input: any AudioByteInput) {
        var stateCont: AsyncStream<StateEvent>.Continuation!
        self.stateEvents = AsyncStream { stateCont = $0 }
        self.stateContinuation = stateCont

        var progressCont: AsyncStream<Double>.Continuation!
        self.progressEvents = AsyncStream { progressCont = $0 }
        self.progressContinuation = progressCont

        self.decoder = AudioDecoder(input: input)
        self.ring = PlanarAudioRingBuffer(capacityFrames: Self.ringCapacityFrames)
        self.decodeLeft = .allocate(capacity: Self.decodeChunkFrames)
        self.decodeRight = .allocate(capacity: Self.decodeChunkFrames)
        self.wakeSource = DispatchSource.makeUserDataOrSource(queue: wakeQueue)

        wakeSource.setEventHandler { [weak self, wakeSource] in
            let flags = WakeFlags(rawValue: wakeSource.data)
            guard !flags.isEmpty, let self else { return }
            Task { await self.handleWake(flags) }
        }
        wakeSource.resume()
    }

    deinit {
        wakeSource.cancel()
        decodeLeft.deallocate()
        decodeRight.deallocate()
    }

    public func prepare() async throws -> AudioStreamInformation {
        try check()
        let info = try await decoder.prepare()
        try check()
        ring.reset()
        anchorPosition = 0
        confirmedPosition = 0
        let filled = try await fillInitialBuffer()
        try check()
        guard filled > 0 else { throw AudioCoreError.invalidMedia }
        let updated = try await decoder.currentInformation()
        information = updated
        confirmedPosition = anchorPosition
        DebugRuntime.log(.musicPlayback, sub: "audio.kernel", event: "prepare.ok", level: .debug, data: .object([
            "position": .number(confirmedPosition),
            "duration": .optional(info.duration),
            "seekable": .bool(info.seekable),
            "bufferedFrames": .int(filled)
        ]))
        stateContinuation.yield(.prepared(updated))
        progressContinuation.yield(confirmedPosition)
        return updated
    }

    public func play(rate requested: Float = 1.0) throws {
        try check()
        guard requested.isFinite, (0.5...3).contains(requested), information != nil else {
            throw AudioCoreError.outputFailed
        }
        if ring.isEOF && ring.availableReadFrames() == 0 {
            finishAtEnd()
            return
        }
        try ensureEngineStarted(rate: requested)
        rate = requested
        isPlaying = true
        ring.setPlaybackActive(true)
        startProgressLoop()
        scheduleRefillIfNeeded()
        DebugRuntime.log(.musicPlayback, sub: "audio.kernel", event: "play", level: .debug, data: .object([
            "rate": .number(Double(requested)),
            "position": .number(position),
            "bufferedFrames": .int(ring.availableReadFrames())
        ]))
        stateContinuation.yield(.playing(rate: requested))
        progressContinuation.yield(position)
    }

    public func pause() {
        seekResumeRate = nil
        guard isPlaying || rate != 0 else {
            if engine?.isRunning == true {
                ring.setPlaybackActive(false)
                engine?.pause()
            }
            return
        }
        let current = position
        confirmedPosition = current
        isPlaying = false
        rate = 0
        ring.setPlaybackActive(false)
        engine?.pause()
        stopProgressLoop()
        DebugRuntime.log(.musicPlayback, sub: "audio.kernel", event: "pause", level: .debug, data: .object([
            "position": .number(current)
        ]))
        stateContinuation.yield(.paused)
        progressContinuation.yield(current)
    }

    public func pauseOutputIfIdle() {
        guard !isPlaying, engine?.isRunning == true else { return }
        ring.setPlaybackActive(false)
        engine?.pause()
    }

    public func setRate(_ requested: Float) throws {
        try check()
        guard requested.isFinite, (0.5...3).contains(requested) else {
            throw AudioCoreError.outputFailed
        }
        timePitchNode?.rate = requested
        if isPlaying {
            rate = requested
            seekResumeRate = requested
            stateContinuation.yield(.playing(rate: requested))
        }
    }

    public func setVolume(_ newVolume: Float) {
        let clamped = newVolume.isFinite ? min(max(newVolume, 0), 1) : 1
        volume = clamped
        engine?.mainMixerNode.outputVolume = clamped
    }

    /// Seeks to `target` seconds. On cancellation or failure, preserves
    /// `confirmedPosition` and propagates the error explicitly.
    public func seek(to target: Double) async throws -> Double {
        try check()
        guard target.isFinite, target >= 0 else { throw AudioCoreError.seekFailed }
        let previous = activeSeekTask
        if isPlaying { seekResumeRate = rate }
        previous?.cancel()
        decoder.interrupt()
        let task = Task { [self] in
            if let previous { _ = try? await previous.value }
            try Task.checkCancellation()
            return try await performSeek(to: target)
        }
        activeSeekTask = task
        do {
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
                decoder.interrupt()
            }
            if activeSeekTask == task { activeSeekTask = nil }
            return result
        } catch {
            if activeSeekTask == task { activeSeekTask = nil }
            throw error
        }
    }

    private func performSeek(to target: Double) async throws -> Double {
        let previousPosition = confirmedPosition
        isPlaying = false
        ring.setPlaybackActive(false)
        stopProgressLoop()
        await cancelDecodeLoop()

        do {
            engine?.pause()
            try await decoder.seek(to: target)
            try check()
            ring.reset()
            timePitchNode?.reset()
            anchorPosition = target
            let filled = try await fillInitialBuffer()
            try check()
            if filled == 0 && !ring.isEOF {
                throw AudioCoreError.seekFailed
            }
            confirmedPosition = anchorPosition
            progressContinuation.yield(confirmedPosition)
            if let activeRate = seekResumeRate {
                if ring.isEOF && ring.availableReadFrames() == 0 {
                    finishAtEnd()
                } else {
                    try ensureEngineStarted(rate: activeRate)
                    rate = activeRate
                    isPlaying = true
                    ring.setPlaybackActive(true)
                    startProgressLoop()
                    scheduleRefillIfNeeded()
                    stateContinuation.yield(.playing(rate: activeRate))
                }
            }
            return confirmedPosition
        } catch {
            if !(error is CancellationError) { confirmedPosition = previousPosition }
            if error is CancellationError {
                throw error
            }
            throw error
        }
    }

    public func close() async throws {
        if let closing {
            try await closing.value
            return
        }
        closed = true
        isPlaying = false
        rate = 0
        ring.setPlaybackActive(false)
        stopProgressLoop()
        teardownEngineSync()
        ring.reset()
        let task = Task { [self] in
            activeSeekTask?.cancel()
            decoder.interrupt()
            if let activeSeekTask { _ = try? await activeSeekTask.value }
            self.activeSeekTask = nil
            await cancelDecodeLoop()
            try await decoder.close()
            stateContinuation.finish()
            progressContinuation.finish()
        }
        closing = task
        try await task.value
    }

    public nonisolated func silenceImmediately() { ring.setPlaybackActive(false) }

    // MARK: - Private

    private func check() throws {
        try Task.checkCancellation()
        if closed { throw CancellationError() }
        if let failure { throw failure }
    }

    private func fillInitialBuffer() async throws -> Int {
        var total = 0
        var firstPositionSet = false
        while ring.availableWriteFrames() >= Self.decodeChunkFrames &&
              ring.availableReadFrames() < Self.highWaterFrames {
            try check()
            guard let decoded = try await decoder.readInto(
                left: decodeLeft,
                right: decodeRight,
                maximumFrames: Self.decodeChunkFrames
            ) else {
                ring.markEOF()
                break
            }
            if !firstPositionSet {
                anchorPosition = decoded.position
                firstPositionSet = true
            }
            let written = ring.write(left: decodeLeft, right: decodeRight, count: decoded.frameCount)
            total += written
            if written < decoded.frameCount { break }
        }
        return total
    }

    private func handleWake(_ flags: WakeFlags) {
        guard !closed else { return }
        if flags.contains(.ended) {
            finishAtEnd()
            return
        }
        if flags.contains(.refill) {
            scheduleRefillIfNeeded()
        }
    }

    private func scheduleRefillIfNeeded() {
        guard !closed, activeSeekTask == nil, !isDecoding, !ring.isEOF,
              ring.availableReadFrames() < Self.highWaterFrames else { return }
        isDecoding = true
        decodeTask = Task { [weak self] in
            await self?.runRefillLoop()
        }
    }

    private func runRefillLoop() async {
        defer { isDecoding = false }
        while !closed && !Task.isCancelled && !ring.isEOF &&
              ring.availableReadFrames() < Self.highWaterFrames &&
              ring.availableWriteFrames() >= Self.decodeChunkFrames {
            do {
                guard let decoded = try await decoder.readInto(
                    left: decodeLeft,
                    right: decodeRight,
                    maximumFrames: Self.decodeChunkFrames
                ) else {
                    ring.markEOF()
                    if isPlaying && ring.availableReadFrames() == 0 {
                        finishAtEnd()
                    }
                    break
                }
                _ = ring.write(left: decodeLeft, right: decodeRight, count: decoded.frameCount)
            } catch is CancellationError {
                break
            } catch {
                failSession(error)
                break
            }
        }
    }

    private func cancelDecodeLoop() async {
        decoder.interrupt()
        if let decodeTask {
            decodeTask.cancel()
            await decodeTask.value
            self.decodeTask = nil
        }
        isDecoding = false
    }

    private func finishAtEnd() {
        guard !closed else { return }
        let finalPosition = position
        confirmedPosition = finalPosition
        isPlaying = false
        rate = 0
        seekResumeRate = nil
        ring.setPlaybackActive(false)
        stopProgressLoop()
        DebugRuntime.log(.musicPlayback, sub: "audio.kernel", event: "ended", level: .info, data: .object([
            "position": .number(finalPosition),
            "underrunCount": .uint64(ring.underrunEventsCount)
        ]))
        progressContinuation.yield(finalPosition)
        stateContinuation.yield(.ended(position: finalPosition))
    }

    private func failSession(_ error: Error) {
        guard !closed, failure == nil else { return }
        failure = error
        isPlaying = false
        rate = 0
        ring.setPlaybackActive(false)
        engine?.pause()
        stopProgressLoop()
        DebugRuntime.logError(.musicPlayback, sub: "audio.kernel", event: "error", error: error)
        stateContinuation.yield(.failed(error))
    }

    private func startProgressLoop() {
        guard progressTask == nil else { return }
        progressTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.progressIntervalNanoseconds)
                guard !Task.isCancelled, let self else { break }
                await self.emitProgressSample()
            }
        }
    }

    private func stopProgressLoop() {
        progressTask?.cancel()
        progressTask = nil
    }

    private func emitProgressSample() {
        guard !closed, isPlaying else { return }
        let current = position
        confirmedPosition = current
        progressContinuation.yield(current)
    }

    // MARK: - AVAudioEngine & SourceNode

    private func ensureEngineStarted(rate requestedRate: Float) throws {
        if engine == nil {
            try buildEngine(rate: requestedRate)
        } else {
            timePitchNode?.rate = requestedRate
            engine?.mainMixerNode.outputVolume = volume
        }
        guard let engine else { throw AudioCoreError.outputFailed }
        if !engine.isRunning {
            try engine.start()
        }
    }

    private func buildEngine(rate requestedRate: Float) throws {
        teardownEngineSync()
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.sampleRate,
            channels: 2,
            interleaved: false
        ) else {
            throw AudioCoreError.outputFailed
        }

        let ringRef = self.ring
        let wakeRef = self.wakeSource
        let lowWater = Self.lowWaterFrames

        let source = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard abl.count >= 2,
                  let leftOut = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let rightOut = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                return noErr
            }
            let result = ringRef.render(frameCount: Int(frameCount), leftOut: leftOut, rightOut: rightOut)
            if result.hitEnd {
                wakeRef.or(data: WakeFlags.ended.rawValue)
            } else if (result.rendered > 0 || result.underrun) && !ringRef.isEOF && ringRef.availableReadFrames() < lowWater {
                wakeRef.or(data: WakeFlags.refill.rawValue)
            }
            return noErr
        }

        let timePitch = AVAudioUnitTimePitch()
        timePitch.rate = requestedRate
        timePitch.pitch = 0

        let newEngine = AVAudioEngine()
        newEngine.attach(source)
        newEngine.attach(timePitch)
        newEngine.connect(source, to: timePitch, format: format)
        newEngine.connect(timePitch, to: newEngine.mainMixerNode, format: format)
        newEngine.mainMixerNode.outputVolume = volume
        newEngine.prepare()

        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: nil
        ) { [weak self] _ in
            Task { await self?.handleConfigurationChange() }
        }

        self.engine = newEngine
        self.sourceNode = source
        self.timePitchNode = timePitch
        self.configObserver = observer
    }

    private func handleConfigurationChange() {
        guard !closed, engine != nil else { return }
        DebugUIMetrics.shared.increment("audio.configChange")
        DebugRuntime.log(.musicPlayback, sub: "audio.kernel", event: "config_change", level: .info)
        let activeRate = rate > 0 ? rate : 1.0
        do {
            try buildEngine(rate: activeRate)
            if isPlaying {
                try engine?.start()
            }
            stateContinuation.yield(.configurationChanged)
        } catch {
            failSession(error)
        }
    }

    private func teardownEngine() async {
        teardownEngineSync()
    }

    private func teardownEngineSync() {
        engine?.mainMixerNode.outputVolume = 0
        timePitchNode?.reset()
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        engine?.stop()
        engine?.reset()
        engine = nil
        sourceNode = nil
        timePitchNode = nil
    }
}

// MARK: - Lock-Free SPSC Planar Float Ring Buffer

private final class PlanarAudioRingBuffer: @unchecked Sendable {
    private let capacity: Int
    private let mask: Int
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>

    private let writeIndex = Atomic<Int>(0)
    private let readIndex = Atomic<Int>(0)
    private let renderedFrames = Atomic<UInt64>(0)
    private let underrunEvents = Atomic<UInt64>(0)
    private let eofReached = Atomic<Bool>(false)
    private let playbackActive = Atomic<Bool>(false)
    private let endNotified = Atomic<Bool>(false)
    private let resetGeneration = Atomic<UInt64>(0)
    private var observedResetGeneration: UInt64 = 0
    private var fadeGain: Float = 0
    private var fadeFramesRemaining = 0
    private var wasPlaybackActive = false

    init(capacityFrames: Int) {
        precondition(capacityFrames > 0 && (capacityFrames & (capacityFrames - 1)) == 0)
        self.capacity = capacityFrames
        self.mask = capacityFrames - 1
        self.left = .allocate(capacity: capacityFrames)
        self.right = .allocate(capacity: capacityFrames)
        self.left.initialize(repeating: 0, count: capacityFrames)
        self.right.initialize(repeating: 0, count: capacityFrames)
    }

    deinit {
        left.deallocate()
        right.deallocate()
    }

    var isEOF: Bool { eofReached.load(ordering: .acquiring) }
    var renderedFramesCount: UInt64 { renderedFrames.load(ordering: .relaxed) }
    var underrunEventsCount: UInt64 { underrunEvents.load(ordering: .relaxed) }

    func availableReadFrames() -> Int {
        writeIndex.load(ordering: .acquiring) - readIndex.load(ordering: .acquiring)
    }

    func availableWriteFrames() -> Int {
        capacity - availableReadFrames()
    }

    func setPlaybackActive(_ active: Bool) {
        playbackActive.store(active, ordering: .releasing)
    }

    func markEOF() {
        eofReached.store(true, ordering: .releasing)
    }

    func reset() {
        playbackActive.store(false, ordering: .releasing)
        readIndex.store(0, ordering: .releasing)
        writeIndex.store(0, ordering: .releasing)
        renderedFrames.store(0, ordering: .releasing)
        eofReached.store(false, ordering: .releasing)
        endNotified.store(false, ordering: .releasing)
        resetGeneration.add(1, ordering: .releasing)
    }

    func write(left srcLeft: UnsafePointer<Float>, right srcRight: UnsafePointer<Float>, count: Int) -> Int {
        let w = writeIndex.load(ordering: .relaxed)
        let r = readIndex.load(ordering: .acquiring)
        let free = capacity - (w - r)
        let toWrite = min(count, free)
        guard toWrite > 0 else { return 0 }

        let start = w & mask
        let first = min(toWrite, capacity - start)
        let second = toWrite - first

        (left + start).update(from: srcLeft, count: first)
        (right + start).update(from: srcRight, count: first)
        if second > 0 {
            left.update(from: srcLeft + first, count: second)
            right.update(from: srcRight + first, count: second)
        }

        writeIndex.store(w + toWrite, ordering: .releasing)
        return toWrite
    }

    func render(frameCount: Int, leftOut: UnsafeMutablePointer<Float>, rightOut: UnsafeMutablePointer<Float>) -> (rendered: Int, hitEnd: Bool, underrun: Bool) {
        guard frameCount > 0 else { return (0, false, false) }
        let currentReset = resetGeneration.load(ordering: .acquiring)
        if currentReset != observedResetGeneration {
            observedResetGeneration = currentReset
            fadeGain = 0
            fadeFramesRemaining = 0
            wasPlaybackActive = false
        }
        let active = playbackActive.load(ordering: .acquiring)
        if active && !wasPlaybackActive {
            fadeFramesRemaining = 32
        } else if !active && wasPlaybackActive {
            fadeFramesRemaining = 64
        }
        wasPlaybackActive = active

        if !active {
            guard fadeFramesRemaining > 0 else {
                leftOut.initialize(repeating: 0, count: frameCount)
                rightOut.initialize(repeating: 0, count: frameCount)
                return (0, false, false)
            }
            let r = readIndex.load(ordering: .relaxed)
            let w = writeIndex.load(ordering: .acquiring)
            let available = max(0, w - r)
            let fadeBudget = min(frameCount, fadeFramesRemaining)
            let toCopy = min(fadeBudget, available)
            if toCopy > 0 {
                let start = r & mask
                let first = min(toCopy, capacity - start)
                let second = toCopy - first
                leftOut.update(from: left + start, count: first)
                rightOut.update(from: right + start, count: first)
                if second > 0 {
                    (leftOut + first).update(from: left, count: second)
                    (rightOut + first).update(from: right, count: second)
                }
                readIndex.store(r + toCopy, ordering: .releasing)
                renderedFrames.add(UInt64(toCopy), ordering: .relaxed)
                for i in 0..<toCopy {
                    fadeGain = max(0, fadeGain - 1.0 / 64.0)
                    leftOut[i] *= fadeGain
                    rightOut[i] *= fadeGain
                }
            }
            if toCopy < frameCount {
                (leftOut + toCopy).initialize(repeating: 0, count: frameCount - toCopy)
                (rightOut + toCopy).initialize(repeating: 0, count: frameCount - toCopy)
            }
            if toCopy < fadeBudget {
                fadeGain = 0
                fadeFramesRemaining = 0
            } else {
                fadeFramesRemaining -= toCopy
            }
            return (toCopy, false, false)
        }

        let r = readIndex.load(ordering: .relaxed), eof = eofReached.load(ordering: .acquiring), w = writeIndex.load(ordering: .acquiring)
        let available = max(0, w - r), toCopy = min(frameCount, available)
        if toCopy > 0 {
            let start = r & mask, first = min(toCopy, capacity - start), second = toCopy - first
            leftOut.update(from: left + start, count: first)
            rightOut.update(from: right + start, count: first)
            if second > 0 {
                (leftOut + first).update(from: left, count: second)
                (rightOut + first).update(from: right, count: second)
            }
            readIndex.store(r + toCopy, ordering: .releasing)
            renderedFrames.add(UInt64(toCopy), ordering: .relaxed)
        }
        if toCopy < frameCount {
            (leftOut + toCopy).initialize(repeating: 0, count: frameCount - toCopy)
            (rightOut + toCopy).initialize(repeating: 0, count: frameCount - toCopy)
        }
        for i in 0..<toCopy {
            if fadeFramesRemaining > 0 {
                fadeGain = min(1, fadeGain + 1.0 / 32.0)
                fadeFramesRemaining -= 1
            } else {
                fadeGain = 1
            }
            leftOut[i] *= fadeGain
            rightOut[i] *= fadeGain
        }
        if toCopy < frameCount && eof && available == toCopy {
            let firstEnd = !endNotified.exchange(true, ordering: .acquiringAndReleasing)
            if firstEnd { playbackActive.store(false, ordering: .releasing) }
            return (toCopy, firstEnd, false)
        }
        if toCopy < frameCount {
            underrunEvents.add(1, ordering: .relaxed)
            return (toCopy, false, true)
        }
        return (toCopy, false, false)
    }
}
#endif
