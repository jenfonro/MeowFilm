//
//  AudioEnginePlayer.swift
//  KSPlayer
//
//  Created by kintan on 2018/3/11.
//

import AVFoundation
import CoreAudio
import os

public protocol AudioOutput: FrameOutput {
    var onFailure: ((NSError) -> Void)? { get set }
    var playbackRate: Float { get set }
    var volume: Float { get set }
    var isMuted: Bool { get set }
    init()
    func prepare(audioFormat: AVAudioFormat)
    func shutdown(completion: @escaping () -> Void)
    func startPlayback(completion: @escaping @Sendable (Bool) -> Void)
}

public extension AudioOutput {
    func startPlayback(completion: @escaping @Sendable (Bool) -> Void) {
        play()
        completion(true)
    }
}

public protocol AudioDynamicsProcessor {
    var audioUnitForDynamicsProcessor: AudioUnit { get }
}

public extension AudioDynamicsProcessor {
    var attackTime: Float {
        get {
            var value = AudioUnitParameterValue(1.0)
            AudioUnitGetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_AttackTime, kAudioUnitScope_Global, 0, &value)
            return value
        }
        set {
            AudioUnitSetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_AttackTime, kAudioUnitScope_Global, 0, AudioUnitParameterValue(newValue), 0)
        }
    }

    var releaseTime: Float {
        get {
            var value = AudioUnitParameterValue(1.0)
            AudioUnitGetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_ReleaseTime, kAudioUnitScope_Global, 0, &value)
            return value
        }
        set {
            AudioUnitSetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_ReleaseTime, kAudioUnitScope_Global, 0, AudioUnitParameterValue(newValue), 0)
        }
    }

    var threshold: Float {
        get {
            var value = AudioUnitParameterValue(1.0)
            AudioUnitGetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_Threshold, kAudioUnitScope_Global, 0, &value)
            return value
        }
        set {
            AudioUnitSetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_Threshold, kAudioUnitScope_Global, 0, AudioUnitParameterValue(newValue), 0)
        }
    }

    var expansionRatio: Float {
        get {
            var value = AudioUnitParameterValue(1.0)
            AudioUnitGetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_ExpansionRatio, kAudioUnitScope_Global, 0, &value)
            return value
        }
        set {
            AudioUnitSetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_ExpansionRatio, kAudioUnitScope_Global, 0, AudioUnitParameterValue(newValue), 0)
        }
    }

    var overallGain: Float {
        get {
            var value = AudioUnitParameterValue(1.0)
            AudioUnitGetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_OverallGain, kAudioUnitScope_Global, 0, &value)
            return value
        }
        set {
            AudioUnitSetParameter(audioUnitForDynamicsProcessor, kDynamicsProcessorParam_OverallGain, kAudioUnitScope_Global, 0, AudioUnitParameterValue(newValue), 0)
        }
    }
}

public final class AudioEngineDynamicsPlayer: AudioEnginePlayer, AudioDynamicsProcessor {
    private let dynamicsProcessor = AVAudioUnitEffect(audioComponentDescription:
        AudioComponentDescription(componentType: kAudioUnitType_Effect,
                                  componentSubType: kAudioUnitSubType_DynamicsProcessor,
                                  componentManufacturer: kAudioUnitManufacturer_Apple,
                                  componentFlags: 0,
                                  componentFlagsMask: 0))
    public var audioUnitForDynamicsProcessor: AudioUnit {
        dynamicsProcessor.audioUnit
    }

    override func audioNodes() -> [AVAudioNode] {
        var nodes: [AVAudioNode] = [dynamicsProcessor]
        nodes.append(contentsOf: super.audioNodes())
        return nodes
    }

    public required init() {
        super.init()
        engine.attach(dynamicsProcessor)
    }
}

public class AudioEnginePlayer: AudioOutput {
    public var onFailure: ((NSError) -> Void)?
    private let renderActivity = AudioRenderActivity()
    private var failed = false
    public let engine = AVAudioEngine()
    private let controlQueue = DispatchQueue(label: "ks.audio.engine.control", qos: .userInteractive)
    private var sourceNode: AVAudioSourceNode?
    private var sourceNodeAudioFormat: AVAudioFormat?
    private var configurationObserver: NSObjectProtocol?
    private var isPlayingIntent = false
    private var _playbackRate: Float = 1
    private var _volume: Float = 1
    private var _isMuted = false

//    private let reverb = AVAudioUnitReverb()
//    private let nbandEQ = AVAudioUnitEQ()
//    private let distortion = AVAudioUnitDistortion()
//    private let delay = AVAudioUnitDelay()
    private let timePitch = AVAudioUnitTimePitch()
    private var sampleSize = UInt32(MemoryLayout<Float>.size)
    private var currentRenderReadOffset = UInt32(0)
    private var outputLatency = TimeInterval(0)
    private var cachedTotalLatency = TimeInterval(0)
    private var renderLock = os_unfair_lock_s()
    private var flushGeneration: UInt64 = 0
    private var sliceStartPTS = CMTime.invalid
    private var slicePosition: Int64 = -1
    private var hasPulledSlice = false
    public weak var renderSource: OutputRenderSourceDelegate?
    private var currentRender: AudioFrame? {
        didSet {
            if currentRender == nil {
                currentRenderReadOffset = 0
            }
        }
    }

    public var playbackRate: Float {
        get { locked { _playbackRate } }
        set {
            let value = min(32, max(1 / 32, newValue))
            locked { _playbackRate = value }
            controlQueue.async { [weak self] in
                guard let self, !self.renderActivity.isClosed else { return }
                self.applyPlaybackRateOnControlQueue(self.locked { self._playbackRate })
            }
        }
    }

    public var volume: Float {
        get { locked { _volume } }
        set {
            locked { _volume = newValue.isFinite ? min(1, max(0, newValue)) : 0 }
            controlQueue.async { [weak self] in self?.applyOutputVolume() }
        }
    }

    public var isMuted: Bool {
        get { locked { _isMuted } }
        set {
            locked { _isMuted = newValue }
            controlQueue.async { [weak self] in self?.applyOutputVolume() }
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        os_unfair_lock_lock(&renderLock)
        defer { os_unfair_lock_unlock(&renderLock) }
        return body()
    }

    private func applyOutputVolume() {
        let (isMuted, volume) = locked { (_isMuted, _volume) }
        engine.mainMixerNode.outputVolume = isMuted ? 0.0 : volume
    }

    public required init() {
        engine.attach(timePitch)
        if let audioUnit = engine.outputNode.audioUnit {
            addRenderNotify(audioUnit: audioUnit)
        }
        #if !os(macOS)
        outputLatency = engine.outputNode.presentationLatency > 0 ? engine.outputNode.presentationLatency : AVAudioSession.sharedInstance().outputLatency
        #endif
        configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let self else { return }
            self.controlQueue.async {
                guard !self.renderActivity.isClosed, let format = self.locked({ self.sourceNodeAudioFormat }) else { return }
                self.prepareOnControlQueue(audioFormat: format, forceRebuild: true, startIfPlaying: false)
                if self.locked({ self.isPlayingIntent }) { try? self.engine.start(); self.updateCachedTotalLatencyOnControlQueue() }
            }
        }
        controlQueue.sync {
            self.timePitch.bypass = abs(self._playbackRate - 1.0) < 0.001
            self.updateCachedTotalLatencyOnControlQueue()
            self.applyOutputVolume()
        }
    }

    private func applyPlaybackRateOnControlQueue(_ rate: Float) {
        let shouldBypass = abs(rate - 1.0) < 0.001
        let bypassChanged = timePitch.bypass != shouldBypass
        timePitch.rate = rate
        if bypassChanged {
            timePitch.bypass = shouldBypass
            AudioUnitReset(timePitch.audioUnit, kAudioUnitScope_Global, 0)
            updateCachedTotalLatencyOnControlQueue()
        }
    }

    private func updateCachedTotalLatencyOnControlQueue() {
        let presentationLatency = engine.outputNode.presentationLatency
        let hardwareLatency = presentationLatency > 0 ? presentationLatency : outputLatency
        let total = hardwareLatency + (timePitch.bypass ? 0 : Double(timePitch.latency))
        locked { cachedTotalLatency = total }
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    public func prepare(audioFormat: AVAudioFormat) {
        guard !renderActivity.isClosed else { return }
        controlQueue.async { [weak self] in
            guard let self else { return }
            self.prepareOnControlQueue(audioFormat: audioFormat, forceRebuild: false, startIfPlaying: self.locked { self.isPlayingIntent })
        }
    }

    private func prepareOnControlQueue(audioFormat: AVAudioFormat, forceRebuild: Bool, startIfPlaying: Bool) {
        guard !renderActivity.isClosed else { return }
        let priorRunning = startIfPlaying
        if !forceRebuild && locked({ sourceNodeAudioFormat == audioFormat }) { return }
        engine.stop(); engine.reset()
        if let sourceNode { engine.detach(sourceNode) }
        sourceNode = nil
        let node = AVAudioSourceNode(format: audioFormat) { [weak self] _, timestamp, frameCount, audioBufferList in
            guard let self, self.renderActivity.begin() else {
                for buffer in UnsafeMutableAudioBufferListPointer(audioBufferList) { if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) } }
                return noErr
            }
            defer { self.renderActivity.end() }
            if timestamp.pointee.mSampleTime == 0 {
                for buffer in UnsafeMutableAudioBufferListPointer(audioBufferList) { if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) } }
                return noErr
            }
            self.audioPlayerShouldInputData(ioData: UnsafeMutableAudioBufferListPointer(audioBufferList), numberOfFrames: frameCount)
            return noErr
        }
        sourceNode = node
        sampleSize = audioFormat.sampleSize
        engine.attach(node)
        var nodes: [AVAudioNode] = [node] + audioNodes()
        if audioFormat.channelCount > 2 { nodes.append(engine.outputNode) }
        engine.connect(nodes: nodes, format: audioFormat)
        configureMaximumFramesPerSlice(nodes: [engine.outputNode, engine.mainMixerNode] + nodes, outputFrames: 4096, upstreamFrames: 16384)
        engine.prepare()
        let (playbackRate, volume, isMuted) = locked { () -> (Float, Float, Bool) in
            sourceNodeAudioFormat = audioFormat
            return (_playbackRate, _volume, _isMuted)
        }
        let shouldBypass = abs(playbackRate - 1.0) < 0.001
        let bypassChanged = timePitch.bypass != shouldBypass
        timePitch.rate = playbackRate
        timePitch.bypass = shouldBypass
        if bypassChanged {
            AudioUnitReset(timePitch.audioUnit, kAudioUnitScope_Global, 0)
        }
        engine.mainMixerNode.outputVolume = isMuted ? 0 : volume
        updateCachedTotalLatencyOnControlQueue()
        if priorRunning && locked({ isPlayingIntent }) { try? engine.start(); updateCachedTotalLatencyOnControlQueue() }
    }

    func audioNodes() -> [AVAudioNode] {
        [timePitch, engine.mainMixerNode]
    }

    private func configureMaximumFramesPerSlice(nodes: [AVAudioNode], outputFrames: UInt32, upstreamFrames: UInt32) {
        for node in nodes {
            let requested = (node === engine.outputNode || node === engine.mainMixerNode) ? outputFrames : upstreamFrames
            var frames = requested
            if let unit = (node as? AVAudioUnit)?.audioUnit ?? (node as? AVAudioIONode)?.audioUnit {
                let status = AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &frames, UInt32(MemoryLayout<UInt32>.size))
                if status != noErr && requested > outputFrames {
                    frames = outputFrames
                    AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &frames, UInt32(MemoryLayout<UInt32>.size))
                }
            }
            node.auAudioUnit.maximumFramesToRender = frames
        }
    }

    func startEngine() throws { try engine.start() }

    public func startPlayback(completion: @escaping @Sendable (Bool) -> Void) {
        let allowed = locked { () -> Bool in
            guard !renderActivity.isClosed, !failed else { return false }
            isPlayingIntent = true
            return true
        }
        guard allowed else { DispatchQueue.main.async { completion(false) }; return }
        controlQueue.async { [weak self] in
            guard let self, !self.renderActivity.isClosed, self.locked({ self.isPlayingIntent }) else {
                DispatchQueue.main.async { completion(false) }; return
            }
            do {
                if !self.engine.isRunning {
                    do { try self.startEngine() }
                    catch {
                        guard !self.renderActivity.isClosed, self.locked({ self.isPlayingIntent }), let format = self.locked({ self.sourceNodeAudioFormat }) else { throw error }
                        self.prepareOnControlQueue(audioFormat: format, forceRebuild: true, startIfPlaying: false)
                        try self.startEngine()
                    }
                }
                self.updateCachedTotalLatencyOnControlQueue()
                guard !self.renderActivity.isClosed, self.locked({ self.isPlayingIntent }) else { self.engine.pause(); DispatchQueue.main.async { completion(false) }; return }
                DispatchQueue.main.async { completion(true) }
            } catch {
                self.locked { self.failed = true; self.isPlayingIntent = false }
                self.engine.stop()
                DispatchQueue.main.async {
                    self.onFailure?(NSError(errorCode: .audioOutputStart))
                    completion(false)
                }
            }
        }
    }

    public func play() { startPlayback { _ in } }

    public func pause() {
        let shouldPause = locked { () -> Bool in
            let wasPlaying = isPlayingIntent
            isPlayingIntent = false
            hasPulledSlice = false
            return wasPlaying
        }
        guard shouldPause else { return }
        controlQueue.async { [weak self] in
            guard let self, !self.locked({ self.isPlayingIntent }), self.engine.isRunning else { return }
            self.engine.pause()
        }
    }

    public func flush() {
        locked {
            flushGeneration &+= 1
            currentRender = nil
            hasPulledSlice = false
            sliceStartPTS = .invalid
            slicePosition = -1
        }
        controlQueue.async { [weak self] in
            guard let self, !self.renderActivity.isClosed else { return }
            AudioUnitReset(self.timePitch.audioUnit, kAudioUnitScope_Global, 0)
            self.updateCachedTotalLatencyOnControlQueue()
        }
    }

    public func shutdown(completion: @escaping () -> Void) {
        locked {
            isPlayingIntent = false
            flushGeneration &+= 1
            hasPulledSlice = false
        }
        renderActivity.close()
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver); self.configurationObserver = nil }
        controlQueue.async { [weak self] in
            guard let self else { completion(); return }
            self.engine.stop(); self.engine.reset()
            if let audioUnit = self.engine.outputNode.audioUnit { AudioUnitRemoveRenderNotify(audioUnit, Self.renderNotify, Unmanaged.passUnretained(self).toOpaque()) }
            if let sourceNode = self.sourceNode { self.engine.detach(sourceNode); self.sourceNode = nil }
            self.renderSource = nil
            self.renderActivity.whenDrained { completion() }
        }
    }

    private func addRenderNotify(audioUnit: AudioUnit) {
        AudioUnitAddRenderNotify(audioUnit, Self.renderNotify, Unmanaged.passUnretained(self).toOpaque())
    }

    private static let renderNotify: AURenderCallback = { refCon, ioActionFlags, inTimeStamp, _, _, _ in
            let `self` = Unmanaged<AudioEnginePlayer>.fromOpaque(refCon).takeUnretainedValue()
            guard self.renderActivity.begin() else { return noErr }
            defer { self.renderActivity.end() }
            autoreleasepool {
                if ioActionFlags.pointee.contains(.unitRenderAction_PostRender) {
                    self.audioPlayerDidRenderSample(sampleTimestamp: inTimeStamp.pointee)
                }
            }
            return noErr
    }

//    private func addRenderCallback(audioUnit: AudioUnit, streamDescription: UnsafePointer<AudioStreamBasicDescription>) {
//        _ = AudioUnitSetProperty(audioUnit,
//                                 kAudioUnitProperty_StreamFormat,
//                                 kAudioUnitScope_Input,
//                                 0,
//                                 streamDescription,
//                                 UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
//        var inputCallbackStruct = AURenderCallbackStruct()
//        inputCallbackStruct.inputProcRefCon = Unmanaged.passUnretained(self).toOpaque()
//        inputCallbackStruct.inputProc = { refCon, _, _, _, inNumberFrames, ioData in
//            guard let ioData else {
//                return noErr
//            }
//            let `self` = Unmanaged<AudioEnginePlayer>.fromOpaque(refCon).takeUnretainedValue()
//            self.audioPlayerShouldInputData(ioData: UnsafeMutableAudioBufferListPointer(ioData), numberOfFrames: inNumberFrames)
//            return noErr
//        }
//        _ = AudioUnitSetProperty(audioUnit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &inputCallbackStruct, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
//    }

    private func audioPlayerShouldInputData(ioData: UnsafeMutableAudioBufferListPointer, numberOfFrames: UInt32) {
        os_unfair_lock_lock(&renderLock)
        defer { os_unfair_lock_unlock(&renderLock) }
        guard isPlayingIntent else {
            hasPulledSlice = false
            for buffer in ioData where buffer.mData != nil { memset(buffer.mData!, 0, Int(buffer.mDataByteSize)) }
            return
        }
        let renderGeneration = flushGeneration
        var ioDataWriteOffset = 0
        var numberOfSamples = numberOfFrames
        var capturedSliceStart = false
        var firstPTS = CMTime.invalid
        var firstPosition: Int64 = -1
        while numberOfSamples > 0 {
            if currentRender == nil {
                currentRender = renderSource?.getAudioOutputRender()
            }
            guard let currentRender else {
                break
            }
            let residueLinesize = currentRender.numberOfSamples - currentRenderReadOffset
            guard residueLinesize > 0 else {
                self.currentRender = nil
                continue
            }
            if sourceNodeAudioFormat != currentRender.audioFormat {
                hasPulledSlice = false
                for buffer in ioData where buffer.mData != nil { memset(buffer.mData!, 0, Int(buffer.mDataByteSize)) }
                runOnMainThread { [weak self] in
                    guard let self else {
                        return
                    }
                    self.prepare(audioFormat: currentRender.audioFormat)
                }
                return
            }
            let framesToCopy = min(numberOfSamples, residueLinesize)
            if !capturedSliceStart && framesToCopy > 0 && currentRender.numberOfSamples > 0 && currentRender.timestamp != Int64.min {
                let sliceStartTimestamp = currentRender.timestamp + currentRender.duration * Int64(currentRenderReadOffset) / Int64(currentRender.numberOfSamples)
                firstPTS = currentRender.timebase.cmtime(for: sliceStartTimestamp)
                firstPosition = currentRender.position
                capturedSliceStart = true
            }
            let bytesToCopy = Int(framesToCopy * sampleSize)
            let offset = Int(currentRenderReadOffset * sampleSize)
            for i in 0 ..< min(ioData.count, currentRender.data.count) {
                if let source = currentRender.data[i], let destination = ioData[i].mData {
                    (destination + ioDataWriteOffset).copyMemory(from: source + offset, byteCount: bytesToCopy)
                }
            }
            numberOfSamples -= framesToCopy
            ioDataWriteOffset += bytesToCopy
            currentRenderReadOffset += framesToCopy
        }
        if renderGeneration != flushGeneration {
            numberOfSamples = numberOfFrames
            capturedSliceStart = false
        }
        let framesCopied = numberOfFrames - numberOfSamples
        if framesCopied > 0 && capturedSliceStart && firstPTS.isValid && firstPTS.seconds.isFinite && !hasPulledSlice {
            sliceStartPTS = firstPTS
            slicePosition = firstPosition
            hasPulledSlice = true
        }
        let sizeCopied = framesCopied * sampleSize
        renderSource?.setAudioUnderrun(numberOfSamples == numberOfFrames)
        for i in 0 ..< ioData.count {
            let sizeLeft = Int(ioData[i].mDataByteSize) - Int(sizeCopied)
            if sizeLeft > 0 {
                memset(ioData[i].mData! + Int(sizeCopied), 0, sizeLeft)
            }
        }
    }

    private func audioPlayerDidRenderSample(sampleTimestamp: AudioTimeStamp) {
        os_unfair_lock_lock(&renderLock)
        guard isPlayingIntent, hasPulledSlice else {
            os_unfair_lock_unlock(&renderLock)
            return
        }
        let pts = sliceStartPTS
        let position = slicePosition
        let latency = cachedTotalLatency
        hasPulledSlice = false
        let source = renderSource
        os_unfair_lock_unlock(&renderLock)
        guard pts.isValid, pts.seconds.isFinite else { return }
        let hostTime = sampleTimestamp.mFlags.contains(.hostTimeValid) && sampleTimestamp.mHostTime > 0
            ? AVAudioTime.seconds(forHostTime: sampleTimestamp.mHostTime) : CACurrentMediaTime()
        source?.setAudio(time: pts, hostTime: hostTime + latency, position: position)
    }
}

extension AVAudioEngine {
    func connect(nodes: [AVAudioNode], format: AVAudioFormat?) {
        if nodes.count < 2 {
            return
        }
        for i in 0 ..< nodes.count - 1 {
            connect(nodes[i], to: nodes[i + 1], format: format)
        }
    }
}
