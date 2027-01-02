import AudioToolbox
import CoreAudio
import Foundation
import OverlookDevice
#if os(visionOS)
@preconcurrency import LiveKitWebRTC
#endif

private struct SoundIsolationInputState {
    var samples: UnsafePointer<Float>?
    var frameCount: UInt32 = 0
}

private func soundIsolationInputRenderCallback(
    _ inRefCon: UnsafeMutableRawPointer,
    _ ioActionFlags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
    _ inTimeStamp: UnsafePointer<AudioTimeStamp>,
    _ inBusNumber: UInt32,
    _ inNumberFrames: UInt32,
    _ ioData: UnsafeMutablePointer<AudioBufferList>?
) -> OSStatus {
    guard let ioData else { return noErr }
    let state = inRefCon.assumingMemoryBound(to: SoundIsolationInputState.self)
    let buffers = UnsafeMutableAudioBufferListPointer(ioData)
    let available = Int(state.pointee.frameCount)
    let requested = Int(inNumberFrames)
    let copyCount = min(available, requested)

    for buffer in buffers {
        guard let dst = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
        if let src = state.pointee.samples, copyCount > 0 {
            dst.update(from: src, count: copyCount)
        }
        if copyCount < requested {
            dst.advanced(by: copyCount).initialize(repeating: 0, count: requested - copyCount)
        }
    }
    return noErr
}

/// Zero-allocation wrapper around Apple's `AUSoundIsolation` audio unit at 48 kHz mono Float32.
public final class AUSoundIsolationProcessor: NSObject, @unchecked Sendable {
    public static let supportedSampleRate: Double = 48_000
    public static let defaultMaxFramesPerSlice: UInt32 = 1024

    public enum SoundType: UInt32, Sendable {
        case highQualityVoice = 0
        case voice = 1

        public static func from(mode: MicrophoneNoiseCancellationMode) -> SoundType? {
            switch mode {
            case .voiceIsolation:
                return .voice
            case .highQualityVoiceIsolation:
                return .highQualityVoice
            case .off, .webrtcNS:
                return nil
            }
        }
    }

    public enum ProcessorError: Error, LocalizedError, Sendable {
        case componentNotFound
        case instantiateFailed(OSStatus)
        case configureFailed(String, OSStatus)
        case initializeFailed(OSStatus)

        public var errorDescription: String? {
            switch self {
            case .componentNotFound:
                return "AUSoundIsolation audio unit is unavailable on this device"
            case .instantiateFailed(let status):
                return "Failed to instantiate AUSoundIsolation (\(status))"
            case .configureFailed(let step, let status):
                return "Failed to configure AUSoundIsolation at \(step) (\(status))"
            case .initializeFailed(let status):
                return "Failed to initialize AUSoundIsolation (\(status))"
            }
        }
    }

    public let soundType: SoundType
    public let maxFramesPerSlice: UInt32
    public private(set) var sampleRate: Double
    public private(set) var reportedLatencySeconds: Double = 0
    public var reportedLatencyMs: Double { reportedLatencySeconds * 1000.0 }
    public private(set) var isBypassed: Bool = false
    public private(set) var lastRenderStatus: OSStatus = noErr

    private var audioUnit: AudioComponentInstance?
    private let inputState: UnsafeMutablePointer<SoundIsolationInputState>
    private let scratchBuffer: UnsafeMutablePointer<Float>
    private let scratchCapacity: Int
    private let outputBufferList: UnsafeMutablePointer<AudioBufferList>
    private var sampleTime: Float64 = 0

    public init(
        soundType: SoundType,
        sampleRate: Double = AUSoundIsolationProcessor.supportedSampleRate,
        maxFramesPerSlice: UInt32 = AUSoundIsolationProcessor.defaultMaxFramesPerSlice
    ) throws {
        self.soundType = soundType
        self.sampleRate = sampleRate
        self.maxFramesPerSlice = max(1, maxFramesPerSlice)
        self.scratchCapacity = Int(self.maxFramesPerSlice)
        self.inputState = UnsafeMutablePointer<SoundIsolationInputState>.allocate(capacity: 1)
        self.inputState.initialize(to: SoundIsolationInputState())
        self.scratchBuffer = UnsafeMutablePointer<Float>.allocate(capacity: self.scratchCapacity)
        self.scratchBuffer.initialize(repeating: 0, count: self.scratchCapacity)
        self.outputBufferList = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: 1)
        self.outputBufferList.pointee.mNumberBuffers = 1
        self.outputBufferList.pointee.mBuffers = AudioBuffer(
            mNumberChannels: 1,
            mDataByteSize: UInt32(self.scratchCapacity * MemoryLayout<Float>.size),
            mData: UnsafeMutableRawPointer(self.scratchBuffer)
        )
        super.init()

        if abs(sampleRate - Self.supportedSampleRate) > 1.0 {
            self.isBypassed = true
            self.reportedLatencySeconds = 0
        } else {
            try setupAudioUnit()
        }
    }

    public convenience init?(
        mode: MicrophoneNoiseCancellationMode,
        sampleRate: Double = AUSoundIsolationProcessor.supportedSampleRate,
        maxFramesPerSlice: UInt32 = AUSoundIsolationProcessor.defaultMaxFramesPerSlice
    ) {
        guard let soundType = SoundType.from(mode: mode) else { return nil }
        try? self.init(soundType: soundType, sampleRate: sampleRate, maxFramesPerSlice: maxFramesPerSlice)
    }

    deinit {
        releaseResources()
        inputState.deinitialize(count: 1)
        inputState.deallocate()
        scratchBuffer.deallocate()
        outputBufferList.deallocate()
    }

    private func setupAudioUnit() throws {
        releaseAudioUnitOnly()

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_AUSoundIsolation,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &desc) else {
            throw ProcessorError.componentNotFound
        }

        var instance: AudioComponentInstance?
        let newStatus = AudioComponentInstanceNew(component, &instance)
        guard newStatus == noErr, let unit = instance else {
            throw ProcessorError.instantiateFailed(newStatus)
        }

        do {
            var format = AudioStreamBasicDescription(
                mSampleRate: Self.supportedSampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved,
                mBytesPerPacket: UInt32(MemoryLayout<Float>.size),
                mFramesPerPacket: 1,
                mBytesPerFrame: UInt32(MemoryLayout<Float>.size),
                mChannelsPerFrame: 1,
                mBitsPerChannel: 32,
                mReserved: 0
            )
            let formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)

            var status = AudioUnitSetProperty(
                unit,
                kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Input,
                0,
                &format,
                formatSize
            )
            guard status == noErr else {
                throw ProcessorError.configureFailed("inputFormat", status)
            }

            status = AudioUnitSetProperty(
                unit,
                kAudioUnitProperty_StreamFormat,
                kAudioUnitScope_Output,
                0,
                &format,
                formatSize
            )
            guard status == noErr else {
                throw ProcessorError.configureFailed("outputFormat", status)
            }

            var maxFrames = maxFramesPerSlice
            status = AudioUnitSetProperty(
                unit,
                kAudioUnitProperty_MaximumFramesPerSlice,
                kAudioUnitScope_Global,
                0,
                &maxFrames,
                UInt32(MemoryLayout<UInt32>.size)
            )
            guard status == noErr else {
                throw ProcessorError.configureFailed("maximumFramesPerSlice", status)
            }

            var callback = AURenderCallbackStruct(
                inputProc: soundIsolationInputRenderCallback,
                inputProcRefCon: UnsafeMutableRawPointer(inputState)
            )
            status = AudioUnitSetProperty(
                unit,
                kAudioUnitProperty_SetRenderCallback,
                kAudioUnitScope_Input,
                0,
                &callback,
                UInt32(MemoryLayout<AURenderCallbackStruct>.size)
            )
            guard status == noErr else {
                throw ProcessorError.configureFailed("renderCallback", status)
            }

            status = AudioUnitSetParameter(
                unit,
                kAUSoundIsolationParam_WetDryMixPercent,
                kAudioUnitScope_Global,
                0,
                100.0,
                0
            )
            guard status == noErr else {
                throw ProcessorError.configureFailed("wetDryMix", status)
            }

            status = AudioUnitSetParameter(
                unit,
                kAUSoundIsolationParam_SoundToIsolate,
                kAudioUnitScope_Global,
                0,
                Float(soundType.rawValue),
                0
            )
            guard status == noErr else {
                throw ProcessorError.configureFailed("soundToIsolate", status)
            }

            status = AudioUnitInitialize(unit)
            guard status == noErr else {
                throw ProcessorError.initializeFailed(status)
            }

            var latency: Float64 = 0
            var latencySize = UInt32(MemoryLayout<Float64>.size)
            let latencyStatus = AudioUnitGetProperty(
                unit,
                kAudioUnitProperty_Latency,
                kAudioUnitScope_Global,
                0,
                &latency,
                &latencySize
            )
            if latencyStatus == noErr, latency.isFinite, latency >= 0 {
                reportedLatencySeconds = latency
            } else {
                reportedLatencySeconds = 0
            }

            audioUnit = unit
            sampleRate = Self.supportedSampleRate
            isBypassed = false
            sampleTime = 0
            lastRenderStatus = noErr
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
    }

    private func releaseAudioUnitOnly() {
        inputState.pointee.samples = nil
        inputState.pointee.frameCount = 0
        if let unit = audioUnit {
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            audioUnit = nil
        }
        reportedLatencySeconds = 0
        sampleTime = 0
    }

    public func releaseResources() {
        releaseAudioUnitOnly()
        isBypassed = true
    }

    public func reset() {
        guard let unit = audioUnit else { return }
        _ = AudioUnitReset(unit, kAudioUnitScope_Global, 0)
        sampleTime = 0
        lastRenderStatus = noErr
    }

    /// Processes `count` mono Float32 samples into the internal scratch buffer or in-place.
    @discardableResult
    public func process(samples: UnsafePointer<Float>, count: Int) -> OSStatus {
        guard count > 0 else { return noErr }
        guard !isBypassed, let unit = audioUnit else {
            lastRenderStatus = noErr
            return noErr
        }
        var offset = 0
        while offset < count {
            let chunk = min(count - offset, scratchCapacity)
            let status = renderChunk(
                unit: unit,
                source: samples.advanced(by: offset),
                destination: scratchBuffer,
                frameCount: chunk
            )
            lastRenderStatus = status
            if status != noErr {
                return status
            }
            offset += chunk
        }
        return noErr
    }

    /// Processes `count` mono Float32 samples from `samples` into `destination` without allocating.
    @discardableResult
    public func process(samples: UnsafePointer<Float>, into destination: UnsafeMutablePointer<Float>, count: Int) -> OSStatus {
        guard count > 0 else { return noErr }
        guard !isBypassed, let unit = audioUnit else {
            if destination != samples {
                destination.update(from: samples, count: count)
            }
            lastRenderStatus = noErr
            return noErr
        }
        var offset = 0
        while offset < count {
            let chunk = min(count - offset, scratchCapacity)
            let status = renderChunk(
                unit: unit,
                source: samples.advanced(by: offset),
                destination: destination.advanced(by: offset),
                frameCount: chunk
            )
            lastRenderStatus = status
            if status != noErr {
                if destination != samples {
                    destination.advanced(by: offset).update(from: samples.advanced(by: offset), count: count - offset)
                }
                return status
            }
            offset += chunk
        }
        return noErr
    }

    /// Processes `count` mono Float32 samples in place using the preallocated scratch buffer.
    @discardableResult
    public func process(inPlace samples: UnsafeMutablePointer<Float>, count: Int) -> OSStatus {
        guard count > 0 else { return noErr }
        guard !isBypassed, let unit = audioUnit else {
            lastRenderStatus = noErr
            return noErr
        }
        var offset = 0
        while offset < count {
            let chunk = min(count - offset, scratchCapacity)
            let chunkPtr = samples.advanced(by: offset)
            let status = renderChunk(
                unit: unit,
                source: chunkPtr,
                destination: scratchBuffer,
                frameCount: chunk
            )
            lastRenderStatus = status
            if status != noErr {
                return status
            }
            chunkPtr.update(from: scratchBuffer, count: chunk)
            offset += chunk
        }
        return noErr
    }

    private func renderChunk(
        unit: AudioComponentInstance,
        source: UnsafePointer<Float>,
        destination: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> OSStatus {
        inputState.pointee.samples = source
        inputState.pointee.frameCount = UInt32(frameCount)

        outputBufferList.pointee.mNumberBuffers = 1
        outputBufferList.pointee.mBuffers.mNumberChannels = 1
        outputBufferList.pointee.mBuffers.mDataByteSize = UInt32(frameCount * MemoryLayout<Float>.size)
        outputBufferList.pointee.mBuffers.mData = UnsafeMutableRawPointer(destination)

        var flags: AudioUnitRenderActionFlags = []
        var timestamp = AudioTimeStamp()
        timestamp.mSampleTime = sampleTime
        timestamp.mFlags = .sampleTimeValid

        let status = AudioUnitRender(
            unit,
            &flags,
            &timestamp,
            0,
            UInt32(frameCount),
            outputBufferList
        )
        inputState.pointee.samples = nil
        inputState.pointee.frameCount = 0
        sampleTime += Float64(frameCount)
        return status
    }
}

#if os(visionOS)
extension AUSoundIsolationProcessor: RTCAudioCustomProcessingDelegate {
    public func audioProcessingInitialize(sampleRate sampleRateHz: Int, channels: Int) {
        let rate = Double(sampleRateHz)
        guard abs(rate - Self.supportedSampleRate) <= 1.0, channels >= 1 else {
            sampleRate = rate
            isBypassed = true
            reportedLatencySeconds = 0
            return
        }
        if audioUnit == nil || abs(sampleRate - Self.supportedSampleRate) > 1.0 {
            do {
                try setupAudioUnit()
            } catch {
                sampleRate = rate
                isBypassed = true
                reportedLatencySeconds = 0
            }
        } else {
            reset()
            isBypassed = false
        }
    }

    public func audioProcessingProcess(audioBuffer: RTCAudioBuffer) {
        guard !isBypassed, audioBuffer.channels >= 1, audioBuffer.frames > 0 else { return }
        _ = process(inPlace: audioBuffer.rawBuffer(forChannel: 0), count: Int(audioBuffer.frames))
    }

    public func audioProcessingRelease() {
        releaseResources()
    }
}
#endif
