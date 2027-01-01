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
    private var sourceNode: AVAudioSourceNode?
    private var sourceNodeAudioFormat: AVAudioFormat?
    private var configurationObserver: NSObjectProtocol?
    private var isPlayingIntent = false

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
    public weak var renderSource: OutputRenderSourceDelegate?
    private var currentRender: AudioFrame? {
        didSet {
            if currentRender == nil {
                currentRenderReadOffset = 0
            }
        }
    }

    public var playbackRate: Float {
        get {
            timePitch.rate
        }
        set {
            timePitch.rate = min(32, max(1 / 32, newValue))
        }
    }

    private var _volume: Float = 1.0
    private var _isMuted = false

    public var volume: Float {
        get { _volume }
        set {
            _volume = newValue.isFinite ? min(1, max(0, newValue)) : 0
            applyOutputVolume()
        }
    }

    public var isMuted: Bool {
        get { _isMuted }
        set {
            _isMuted = newValue
            applyOutputVolume()
        }
    }

    private func applyOutputVolume() {
        engine.mainMixerNode.outputVolume = _isMuted ? 0.0 : _volume
    }

    public required init() {
        engine.attach(timePitch)
        if let audioUnit = engine.outputNode.audioUnit {
            addRenderNotify(audioUnit: audioUnit)
        }
        #if !os(macOS)
        outputLatency = engine.outputNode.presentationLatency > 0 ? engine.outputNode.presentationLatency : AVAudioSession.sharedInstance().outputLatency
        #endif
        configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self, let format = self.sourceNodeAudioFormat, !self.renderActivity.isClosed else { return }
            let shouldResume = self.isPlayingIntent
            self.sourceNodeAudioFormat = nil
            self.prepare(audioFormat: format)
            if shouldResume { self.play() }
        }
        updateCachedTotalLatency()
        applyOutputVolume()
    }

    private func updateCachedTotalLatency() {
        let hardwareLatency = engine.outputNode.presentationLatency > 0 ? engine.outputNode.presentationLatency : outputLatency
        let total = hardwareLatency + Double(timePitch.latency)
        os_unfair_lock_lock(&renderLock)
        cachedTotalLatency = total
        os_unfair_lock_unlock(&renderLock)
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
    }

    public func prepare(audioFormat: AVAudioFormat) {
        guard !renderActivity.isClosed else { return }
        if sourceNodeAudioFormat == audioFormat {
            return
        }
        sourceNodeAudioFormat = audioFormat
        KSLog("[audio] outputFormat AudioFormat: \(audioFormat)")
        if let channelLayout = audioFormat.channelLayout {
            KSLog("[audio] outputFormat channelLayout \(channelLayout.channelDescriptions)")
        }
        let isRunning = engine.isRunning
        let playbackRate = timePitch.rate
        engine.stop()
        engine.reset()
        if let sourceNode { engine.detach(sourceNode) }
        sourceNode = nil
        sourceNode = AVAudioSourceNode(format: audioFormat) { [weak self] _, timestamp, frameCount, audioBufferList in
            guard let self, self.renderActivity.begin() else {
                for buffer in UnsafeMutableAudioBufferListPointer(audioBufferList) {
                    if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
                }
                return noErr
            }
            defer { self.renderActivity.end() }
            if timestamp.pointee.mSampleTime == 0 {
                for buffer in UnsafeMutableAudioBufferListPointer(audioBufferList) {
                    if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
                }
                return noErr
            }
            self.audioPlayerShouldInputData(ioData: UnsafeMutableAudioBufferListPointer(audioBufferList), numberOfFrames: frameCount)
            return noErr
        }
        guard let sourceNode else {
            return
        }
        KSLog("[audio] new sourceNode inputFormat: \(sourceNode.inputFormat(forBus: 0))")
        sampleSize = audioFormat.sampleSize
        engine.attach(sourceNode)
        var nodes: [AVAudioNode] = [sourceNode]
        nodes.append(contentsOf: audioNodes())
        if audioFormat.channelCount > 2 {
            nodes.append(engine.outputNode)
        }
        // 一定要传入format，这样多音轨音响才不会有问题。
        engine.connect(nodes: nodes, format: audioFormat)
        timePitch.rate = playbackRate
        configureMaximumFramesPerSlice(nodes: [engine.outputNode, engine.mainMixerNode] + nodes, outputFrames: 4096, upstreamFrames: 16384)
        engine.prepare()
        updateCachedTotalLatency()
        applyOutputVolume()
        if isRunning {
            play()
            // 从多声道切换到2声道马上调用start会不生效。需要异步主线程才可以
            DispatchQueue.main.async { [weak self] in
                self?.play()
            }
        }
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

    func startEngine() throws {
        try engine.start()
    }

    public func play() {
        guard !renderActivity.isClosed, !failed else { return }
        isPlayingIntent = true
        if !engine.isRunning {
            do {
                try startEngine()
            } catch {
                failed = true
                isPlayingIntent = false
                engine.stop()
                onFailure?(NSError(errorCode: .audioOutputStart))
            }
        }
    }

    public func pause() {
        isPlayingIntent = false
        if engine.isRunning {
            engine.pause()
        }
    }

    public func flush() {
        let updateLatency = { () -> (Double, Double) in
            let presentationLatency = self.engine.outputNode.presentationLatency
            let hardwareLatency = presentationLatency > 0 ? presentationLatency : self.outputLatency
            #if os(macOS)
            return (hardwareLatency, hardwareLatency + Double(self.timePitch.latency))
            #else
            let output = presentationLatency > 0 ? presentationLatency : AVAudioSession.sharedInstance().outputLatency
            return (output, hardwareLatency + Double(self.timePitch.latency))
            #endif
        }
        let latency = Thread.isMainThread ? updateLatency() : DispatchQueue.main.sync(execute: updateLatency)
        os_unfair_lock_lock(&renderLock)
        flushGeneration &+= 1
        currentRender = nil
        #if !os(macOS)
        outputLatency = latency.0
        #endif
        cachedTotalLatency = latency.1
        os_unfair_lock_unlock(&renderLock)
    }

    public func shutdown(completion: @escaping () -> Void) {
        isPlayingIntent = false
        renderActivity.close()
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        engine.stop()
        engine.reset()
        if let audioUnit = engine.outputNode.audioUnit {
            AudioUnitRemoveRenderNotify(audioUnit, Self.renderNotify, Unmanaged.passUnretained(self).toOpaque())
        }
        if let sourceNode {
            engine.detach(sourceNode)
            self.sourceNode = nil
        }
        renderSource = nil
        renderActivity.whenDrained { [self] in
            os_unfair_lock_lock(&renderLock)
            flushGeneration &+= 1
            currentRender = nil
            os_unfair_lock_unlock(&renderLock)
            completion()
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
        let renderGeneration = flushGeneration
        var ioDataWriteOffset = 0
        var numberOfSamples = numberOfFrames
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
        if renderGeneration != flushGeneration { numberOfSamples = numberOfFrames }
        let sizeCopied = (numberOfFrames - numberOfSamples) * sampleSize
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
        defer { os_unfair_lock_unlock(&renderLock) }
        if let currentRender {
            let currentPreparePosition = currentRender.timestamp + currentRender.duration * Int64(currentRenderReadOffset) / Int64(currentRender.numberOfSamples)
            if currentPreparePosition > 0 {
                var time = currentRender.timebase.cmtime(for: currentPreparePosition)
                let hostTime = sampleTimestamp.mFlags.contains(.hostTimeValid) && sampleTimestamp.mHostTime > 0
                    ? AVAudioTime.seconds(forHostTime: sampleTimestamp.mHostTime) : CACurrentMediaTime()
                renderSource?.setAudio(time: time, hostTime: hostTime + cachedTotalLatency, position: currentRender.position)
            }
        }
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
