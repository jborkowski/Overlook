#if os(macOS) && canImport(WebRTC)
import Foundation
import AudioUnit
import CoreAudio
import OverlookWebRTCBridge
@preconcurrency import WebRTC

final class WebRTCAudioDevice: NSObject, RTCAudioDevice {
    fileprivate var delegate: RTCAudioDeviceDelegate?

    private let inputDeviceUID: String?
    private let outputDeviceUID: String?

    fileprivate var inputUnit: AudioComponentInstance?
    fileprivate var outputUnit: AudioComponentInstance?

    fileprivate var inputBufferList: UnsafeMutablePointer<AudioBufferList>?
    private var inputBufferData: UnsafeMutableRawPointer?
    private var inputBufferCapacityFrames: UInt32 = 0

    private var _isInitialized: Bool = false
    private var _isPlayoutInitialized: Bool = false
    private var _isRecordingInitialized: Bool = false
    private var _isPlaying: Bool = false
    private var _isRecording: Bool = false

    private var inputSampleRate: Double = 48_000
    private var outputSampleRate: Double = 48_000

    private var inputIOBufferDurationValue: TimeInterval = 0.01
    private var outputIOBufferDurationValue: TimeInterval = 0.01

    private var inputChannels: Int = 1
    private var outputChannels: Int = 1

    private var inputLatencyValue: TimeInterval = 0
    private var outputLatencyValue: TimeInterval = 0

    init(inputDeviceUID: String?, outputDeviceUID: String?) {
        self.inputDeviceUID = inputDeviceUID?.isEmpty == true ? nil : inputDeviceUID
        self.outputDeviceUID = outputDeviceUID?.isEmpty == true ? nil : outputDeviceUID
        super.init()
    }

    var deviceInputSampleRate: Double { inputSampleRate }
    var inputIOBufferDuration: TimeInterval { inputIOBufferDurationValue }
    var inputNumberOfChannels: Int { inputChannels }
    var inputLatency: TimeInterval { inputLatencyValue }

    var deviceOutputSampleRate: Double { outputSampleRate }
    var outputIOBufferDuration: TimeInterval { outputIOBufferDurationValue }
    var outputNumberOfChannels: Int { outputChannels }
    var outputLatency: TimeInterval { outputLatencyValue }

    var isInitialized: Bool { _isInitialized }
    var isPlayoutInitialized: Bool { _isPlayoutInitialized }
    var isPlaying: Bool { _isPlaying }
    var isRecordingInitialized: Bool { _isRecordingInitialized }
    var isRecording: Bool { _isRecording }

    func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
        self.delegate = delegate
        inputSampleRate = delegate.preferredInputSampleRate
        outputSampleRate = delegate.preferredOutputSampleRate
        inputIOBufferDurationValue = delegate.preferredInputIOBufferDuration
        outputIOBufferDurationValue = delegate.preferredOutputIOBufferDuration
        _isInitialized = true
        return true
    }

    func terminateDevice() -> Bool {
        _ = stopPlayout()
        _ = stopRecording()

        if let unit = outputUnit {
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        outputUnit = nil
        _isPlayoutInitialized = false

        if let unit = inputUnit {
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        inputUnit = nil
        _isRecordingInitialized = false

        inputBufferList?.deallocate()
        inputBufferList = nil
        inputBufferData?.deallocate()
        inputBufferData = nil
        inputBufferCapacityFrames = 0

        delegate = nil
        _isInitialized = false
        return true
    }

    func initializePlayout() -> Bool {
        guard _isInitialized else { return false }
        guard outputUnit == nil else {
            _isPlayoutInitialized = true
            return true
        }

        guard let unit = createHALUnit(deviceID: resolveOutputDeviceID(), enableInput: false) else { return false }
        outputUnit = unit

        let format = makeLinearPCMFormat(sampleRate: outputSampleRate, channels: outputChannels)
        guard configureAudioUnit(
            unit,
            format: format,
            formatScope: kAudioUnitScope_Input,
            formatBus: 0,
            callbackProperty: kAudioUnitProperty_SetRenderCallback,
            callbackScope: kAudioUnitScope_Input,
            callbackBus: 0,
            callbackProc: playoutRenderCallback
        ) else {
            AudioComponentInstanceDispose(unit)
            outputUnit = nil
            return false
        }

        _isPlayoutInitialized = true
        return true
    }

    func startPlayout() -> Bool {
        guard _isPlayoutInitialized, let unit = outputUnit else { return false }
        if _isPlaying { return true }
        let status = AudioOutputUnitStart(unit)
        guard status == noErr else { return false }
        _isPlaying = true
        return true
    }

    func stopPlayout() -> Bool {
        guard let unit = outputUnit else {
            _isPlaying = false
            return true
        }
        if !_isPlaying { return true }
        let status = AudioOutputUnitStop(unit)
        guard status == noErr else { return false }
        _isPlaying = false
        return true
    }

    func initializeRecording() -> Bool {
        guard _isInitialized else { return false }
        guard inputUnit == nil else {
            _isRecordingInitialized = true
            return true
        }

        guard let unit = createHALUnit(deviceID: resolveInputDeviceID(), enableInput: true) else { return false }
        inputUnit = unit

        let format = makeLinearPCMFormat(sampleRate: inputSampleRate, channels: inputChannels)
        if inputBufferList == nil {
            allocateInputBufferIfNeeded(sampleRate: inputSampleRate)
        }
        guard configureAudioUnit(
            unit,
            format: format,
            formatScope: kAudioUnitScope_Output,
            formatBus: 1,
            callbackProperty: kAudioOutputUnitProperty_SetInputCallback,
            callbackScope: kAudioUnitScope_Global,
            callbackBus: 0,
            callbackProc: recordingInputCallback
        ) else {
            AudioComponentInstanceDispose(unit)
            inputUnit = nil
            return false
        }

        _isRecordingInitialized = true
        return true
    }

    func startRecording() -> Bool {
        guard _isRecordingInitialized, let unit = inputUnit else { return false }
        if _isRecording { return true }
        let status = AudioOutputUnitStart(unit)
        guard status == noErr else { return false }
        _isRecording = true
        return true
    }

    func stopRecording() -> Bool {
        guard let unit = inputUnit else {
            _isRecording = false
            return true
        }
        if !_isRecording { return true }
        let status = AudioOutputUnitStop(unit)
        guard status == noErr else { return false }
        _isRecording = false
        return true
    }

    private func resolveInputDeviceID() -> AudioDeviceID {
        if let uid = inputDeviceUID, let id = CoreAudioDevices.deviceID(forUID: uid) {
            return id
        }
        return defaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
    }

    private func resolveOutputDeviceID() -> AudioDeviceID {
        if let uid = outputDeviceUID, let id = CoreAudioDevices.deviceID(forUID: uid) {
            return id
        }
        return defaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice)
    }

    private func defaultDeviceID(selector: AudioObjectPropertySelector) -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(0)
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &deviceID)
        if status != noErr { return AudioDeviceID(0) }
        return deviceID
    }

    private func makeLinearPCMFormat(sampleRate: Double, channels: Int) -> AudioStreamBasicDescription {
        let bytesPerFrame = UInt32(channels * 2)
        return AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 16,
            mReserved: 0
        )
    }

    private func configureAudioUnit(
        _ unit: AudioComponentInstance,
        format: AudioStreamBasicDescription,
        formatScope: AudioUnitScope,
        formatBus: AudioUnitElement,
        callbackProperty: AudioUnitPropertyID,
        callbackScope: AudioUnitScope,
        callbackBus: AudioUnitElement,
        callbackProc: @escaping AURenderCallback
    ) -> Bool {
        var mutableFormat = format
        var status = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            formatScope,
            formatBus,
            &mutableFormat,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard status == noErr else { return false }

        var callback = AURenderCallbackStruct(
            inputProc: callbackProc,
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        status = AudioUnitSetProperty(
            unit,
            callbackProperty,
            callbackScope,
            callbackBus,
            &callback,
            UInt32(MemoryLayout<AURenderCallbackStruct>.size)
        )
        guard status == noErr else { return false }

        return AudioUnitInitialize(unit) == noErr
    }

    private func createHALUnit(deviceID: AudioDeviceID, enableInput: Bool) -> AudioComponentInstance? {
        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else { return nil }

        var unit: AudioComponentInstance?
        guard AudioComponentInstanceNew(comp, &unit) == noErr, let unit else { return nil }

        var inputFlag: UInt32 = enableInput ? 1 : 0
        var outputFlag: UInt32 = enableInput ? 0 : 1
        var device = deviceID
        let ok = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &inputFlag, UInt32(MemoryLayout<UInt32>.size)) == noErr
            && AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &outputFlag, UInt32(MemoryLayout<UInt32>.size)) == noErr
            && AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr
        guard ok else {
            AudioComponentInstanceDispose(unit)
            return nil
        }

        return unit
    }

    fileprivate func deliverRecordingData(
        flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timeStamp: UnsafePointer<AudioTimeStamp>,
        bus: Int,
        frames: UInt32
    ) -> OSStatus {
        guard let unit = inputUnit, let delegate, let bufferList = inputBufferList else { return noErr }
        guard frames <= inputBufferCapacityFrames else { return kAudioUnitErr_TooManyFramesToProcess }
        bufferList.pointee.mBuffers.mDataByteSize = frames * UInt32(inputChannels * MemoryLayout<Int16>.size)
        var renderFlags = AudioUnitRenderActionFlags(rawValue: 0)
        let status = AudioUnitRender(unit, &renderFlags, timeStamp, 1, frames, bufferList)
        guard status == noErr else { return status }
        return delegate.deliverRecordedData(flags, timeStamp, bus, frames, UnsafePointer(bufferList), nil, nil)
    }

    private func allocateInputBufferIfNeeded(sampleRate: Double) {
        let framesPerBuffer = max(UInt32(sampleRate * inputIOBufferDurationValue), 256)
        inputBufferCapacityFrames = max(framesPerBuffer, 4096)
        let bytes = Int(inputBufferCapacityFrames) * inputChannels * MemoryLayout<Int16>.size

        inputBufferData?.deallocate()
        inputBufferData = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: MemoryLayout<Int16>.alignment)

        inputBufferList?.deallocate()
        inputBufferList = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: 1)
        inputBufferList?.pointee.mNumberBuffers = 1
        inputBufferList?.pointee.mBuffers.mNumberChannels = UInt32(inputChannels)
        inputBufferList?.pointee.mBuffers.mDataByteSize = UInt32(bytes)
        inputBufferList?.pointee.mBuffers.mData = inputBufferData
    }
}

private let playoutRenderCallback: AURenderCallback = { refCon, flags, timeStamp, bus, frames, data in
    let device = Unmanaged<WebRTCAudioDevice>.fromOpaque(refCon).takeUnretainedValue()
    guard let delegate = device.delegate, let data else { return noErr }
    return delegate.getPlayoutData(flags, timeStamp, Int(bus), frames, data)
}

private let recordingInputCallback: AURenderCallback = { refCon, flags, timeStamp, bus, frames, _ in
    let device = Unmanaged<WebRTCAudioDevice>.fromOpaque(refCon).takeUnretainedValue()
    return device.deliverRecordingData(flags: flags, timeStamp: timeStamp, bus: Int(bus), frames: frames)
}
#endif
