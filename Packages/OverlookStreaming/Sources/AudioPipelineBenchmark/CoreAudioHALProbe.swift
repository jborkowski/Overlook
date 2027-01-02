#if os(macOS)
import AudioUnit
import CoreAudio
import Foundation
import OverlookStreaming
import Synchronization

enum CoreAudioHALProbe {
    static func defaultDeviceID(selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        return deviceID
    }

    static func enumerateDeviceLatencies() -> [CoreAudioDeviceLatencyReport] {
        let defaultIn = defaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
        let defaultOut = defaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice)

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize)
        guard status == noErr, dataSize > 0 else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.stride
        var ids = Array(repeating: AudioDeviceID(0), count: count)
        status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &ids)
        guard status == noErr else { return [] }

        var reports: [CoreAudioDeviceLatencyReport] = []
        for id in ids {
            guard let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(id, selector: kAudioObjectPropertyName) else {
                continue
            }
            for (scope, scopeLabel, defaultID) in [
                (kAudioDevicePropertyScopeInput, "input", defaultIn),
                (kAudioDevicePropertyScopeOutput, "output", defaultOut),
            ] {
                let channels = channelCount(deviceID: id, scope: scope)
                guard channels > 0 else { continue }
                if let report = inspectDevice(
                    id: id,
                    uid: uid,
                    name: name,
                    scope: scope,
                    scopeLabel: scopeLabel,
                    channels: channels,
                    isDefault: id == defaultID
                ) {
                    reports.append(report)
                }
            }
        }
        return reports.sorted { ($0.scope, $0.name.lowercased()) < ($1.scope, $1.name.lowercased()) }
    }

    static func inspectDevice(
        id: AudioDeviceID,
        uid: String,
        name: String,
        scope: AudioObjectPropertyScope,
        scopeLabel: String,
        channels: Int,
        isDefault: Bool
    ) -> CoreAudioDeviceLatencyReport? {
        let sampleRate = float64Property(id, selector: kAudioDevicePropertyNominalSampleRate, scope: scope)
            ?? float64Property(id, selector: kAudioDevicePropertyNominalSampleRate, scope: kAudioObjectPropertyScopeGlobal)
            ?? 48_000.0
        guard sampleRate > 0 else { return nil }

        let transportRaw = uint32Property(id, selector: kAudioDevicePropertyTransportType, scope: kAudioObjectPropertyScopeGlobal) ?? 0
        let isBluetooth = transportRaw == kAudioDeviceTransportTypeBluetooth || transportRaw == kAudioDeviceTransportTypeBluetoothLE
        let transportLabel = transportName(transportRaw)

        let devLatency = uint32Property(id, selector: kAudioDevicePropertyLatency, scope: scope) ?? 0
        let streamLatency = streamLatencyFrames(deviceID: id, scope: scope)
        let safetyOffset = uint32Property(id, selector: kAudioDevicePropertySafetyOffset, scope: scope) ?? 0
        let bufferFrames = uint32Property(id, selector: kAudioDevicePropertyBufferFrameSize, scope: scope)
            ?? uint32Property(id, selector: kAudioDevicePropertyBufferFrameSize, scope: kAudioObjectPropertyScopeGlobal)
            ?? 0
        let frameRange = bufferFrameSizeRange(deviceID: id, scope: scope)

        let isInput = (scope == kAudioDevicePropertyScopeInput)
        let auLatencySec = probeAudioUnitLatencySeconds(deviceID: id, isInput: isInput)
        let auLatencyMs = auLatencySec.map { $0 * 1000.0 }

        let totalFrames = devLatency &+ streamLatency &+ safetyOffset &+ bufferFrames
        let totalMs = (Double(totalFrames) / sampleRate) * 1000.0 + (auLatencyMs ?? 0.0)
        let modelLatencyMs = CoreAudioDevices.latencyInfo(for: id, scope: scope).map { $0.totalHardwareLatencySeconds * 1000.0 }

        return CoreAudioDeviceLatencyReport(
            deviceID: id,
            uid: uid,
            name: name,
            scope: scopeLabel,
            isDefault: isDefault,
            sampleRateHz: sampleRate,
            channelCount: channels,
            transportType: transportLabel,
            isBluetooth: isBluetooth,
            deviceLatencyFrames: devLatency,
            streamLatencyFrames: streamLatency,
            safetyOffsetFrames: safetyOffset,
            bufferFrameSizeFrames: bufferFrames,
            minBufferFrameSizeFrames: frameRange.min,
            maxBufferFrameSizeFrames: frameRange.max,
            audioUnitLatencyMs: auLatencyMs,
            totalHardwareFrames: totalFrames,
            directlyMeasuredHalLatencyMs: totalMs,
            coreAudioDevicesModelLatencyMs: modelLatencyMs
        )
    }

    static func probeAudioUnitJitter(
        isInput: Bool,
        requestedBufferFrames: UInt32? = nil,
        targetCallbacks: Int = 250,
        timeoutSeconds: Double = 3.0
    ) -> AudioUnitJitterReport {
        let scopeLabel = isInput ? "input" : "output"
        let selector: AudioObjectPropertySelector = isInput
            ? kAudioHardwarePropertyDefaultInputDevice
            : kAudioHardwarePropertyDefaultOutputDevice

        guard let deviceID = defaultDeviceID(selector: selector) else {
            return AudioUnitJitterReport(
                scope: scopeLabel,
                deviceName: nil,
                requestedBufferFrames: requestedBufferFrames,
                available: false,
                startDurationMs: nil,
                stopDurationMs: nil,
                sampleRateHz: nil,
                bufferFrameSizeFrames: nil,
                nominalCallbackPeriodMs: nil,
                callbackCount: 0,
                p50DeltaMs: nil,
                p95DeltaMs: nil,
                maxDeltaMs: nil,
                p95JitterMs: nil,
                maxJitterMs: nil,
                errorMessage: "No default \(scopeLabel) device (kAudioObjectUnknown)"
            )
        }

        let name = stringProperty(deviceID, selector: kAudioObjectPropertyName)
        let scope: AudioObjectPropertyScope = isInput ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput
        let channels = channelCount(deviceID: deviceID, scope: scope)
        guard channels > 0 else {
            return AudioUnitJitterReport(
                scope: scopeLabel,
                deviceName: name,
                requestedBufferFrames: requestedBufferFrames,
                available: false,
                startDurationMs: nil,
                stopDurationMs: nil,
                sampleRateHz: nil,
                bufferFrameSizeFrames: nil,
                nominalCallbackPeriodMs: nil,
                callbackCount: 0,
                p50DeltaMs: nil,
                p95DeltaMs: nil,
                maxDeltaMs: nil,
                p95JitterMs: nil,
                maxJitterMs: nil,
                errorMessage: "Default \(scopeLabel) device reports 0 channels"
            )
        }

        let sampleRate = float64Property(deviceID, selector: kAudioDevicePropertyNominalSampleRate, scope: scope) ?? 48_000.0
        let originalBufferFrames = uint32Property(deviceID, selector: kAudioDevicePropertyBufferFrameSize, scope: scope) ?? 512
        var activeBufferFrames = originalBufferFrames
        if let requestedBufferFrames {
            CoreAudioDevices.clearSystemPowerSavingHint()
            activeBufferFrames = CoreAudioDevices.setBufferFrameSize(requestedBufferFrames, on: deviceID, scope: scope)
        }
        defer {
            if requestedBufferFrames != nil, activeBufferFrames != originalBufferFrames {
                _ = CoreAudioDevices.setBufferFrameSize(originalBufferFrames, on: deviceID, scope: scope)
            }
        }
        let bufferFrames = activeBufferFrames

        guard let unit = createConfiguredHALUnit(deviceID: deviceID, isInput: isInput) else {
            return AudioUnitJitterReport(
                scope: scopeLabel,
                deviceName: name,
                requestedBufferFrames: requestedBufferFrames,
                available: false,
                startDurationMs: nil,
                stopDurationMs: nil,
                sampleRateHz: sampleRate,
                bufferFrameSizeFrames: bufferFrames,
                nominalCallbackPeriodMs: nil,
                callbackCount: 0,
                p50DeltaMs: nil,
                p95DeltaMs: nil,
                maxDeltaMs: nil,
                p95JitterMs: nil,
                maxJitterMs: nil,
                errorMessage: "Failed to create AUHAL unit"
            )
        }
        defer {
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }

        let streamChannels = min(max(1, channels), 2)
        let bytesPerFrame = UInt32(streamChannels * MemoryLayout<Float32>.size)
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: UInt32(streamChannels),
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let formatScope: AudioUnitScope = isInput ? kAudioUnitScope_Output : kAudioUnitScope_Input
        let formatBus: AudioUnitElement = isInput ? 1 : 0
        var status = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_StreamFormat,
            formatScope,
            formatBus,
            &asbd,
            UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        )
        guard status == noErr else {
            return AudioUnitJitterReport(
                scope: scopeLabel,
                deviceName: name,
                requestedBufferFrames: requestedBufferFrames,
                available: false,
                startDurationMs: nil,
                stopDurationMs: nil,
                sampleRateHz: sampleRate,
                bufferFrameSizeFrames: bufferFrames,
                nominalCallbackPeriodMs: nil,
                callbackCount: 0,
                p50DeltaMs: nil,
                p95DeltaMs: nil,
                maxDeltaMs: nil,
                p95JitterMs: nil,
                maxJitterMs: nil,
                errorMessage: "AudioUnitSetProperty(StreamFormat) failed: \(status)"
            )
        }

        var maxFrames: UInt32 = 4096
        _ = AudioUnitSetProperty(
            unit,
            kAudioUnitProperty_MaximumFramesPerSlice,
            kAudioUnitScope_Global,
            0,
            &maxFrames,
            UInt32(MemoryLayout<UInt32>.size)
        )

        let context = JitterCaptureContext.allocate(capacity: targetCallbacks, channels: streamChannels, maxFrames: maxFrames)
        defer { JitterCaptureContext.deallocate(context) }

        var callback = AURenderCallbackStruct(
            inputProc: isInput ? halInputJitterCallback : halOutputSilenceJitterCallback,
            inputProcRefCon: UnsafeMutableRawPointer(context)
        )
        let cbProp: AudioUnitPropertyID = isInput ? kAudioOutputUnitProperty_SetInputCallback : kAudioUnitProperty_SetRenderCallback
        let cbScope: AudioUnitScope = isInput ? kAudioUnitScope_Global : kAudioUnitScope_Input
        let cbBus: AudioUnitElement = 0

        status = AudioUnitSetProperty(unit, cbProp, cbScope, cbBus, &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        guard status == noErr else {
            return AudioUnitJitterReport(
                scope: scopeLabel,
                deviceName: name,
                requestedBufferFrames: requestedBufferFrames,
                available: false,
                startDurationMs: nil,
                stopDurationMs: nil,
                sampleRateHz: sampleRate,
                bufferFrameSizeFrames: bufferFrames,
                nominalCallbackPeriodMs: nil,
                callbackCount: 0,
                p50DeltaMs: nil,
                p95DeltaMs: nil,
                maxDeltaMs: nil,
                p95JitterMs: nil,
                maxJitterMs: nil,
                errorMessage: "AudioUnitSetProperty(Callback) failed: \(status)"
            )
        }

        status = AudioUnitInitialize(unit)
        guard status == noErr else {
            return AudioUnitJitterReport(
                scope: scopeLabel,
                deviceName: name,
                requestedBufferFrames: requestedBufferFrames,
                available: false,
                startDurationMs: nil,
                stopDurationMs: nil,
                sampleRateHz: sampleRate,
                bufferFrameSizeFrames: bufferFrames,
                nominalCallbackPeriodMs: nil,
                callbackCount: 0,
                p50DeltaMs: nil,
                p95DeltaMs: nil,
                maxDeltaMs: nil,
                p95JitterMs: nil,
                maxJitterMs: nil,
                errorMessage: "AudioUnitInitialize failed: \(status)"
            )
        }

        let startNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        status = AudioOutputUnitStart(unit)
        let startedNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        guard status == noErr else {
            return AudioUnitJitterReport(
                scope: scopeLabel,
                deviceName: name,
                requestedBufferFrames: requestedBufferFrames,
                available: false,
                startDurationMs: nil,
                stopDurationMs: nil,
                sampleRateHz: sampleRate,
                bufferFrameSizeFrames: bufferFrames,
                nominalCallbackPeriodMs: nil,
                callbackCount: 0,
                p50DeltaMs: nil,
                p95DeltaMs: nil,
                maxDeltaMs: nil,
                p95JitterMs: nil,
                maxJitterMs: nil,
                errorMessage: "AudioOutputUnitStart failed: \(status)"
            )
        }

        let deadlineNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + UInt64(timeoutSeconds * 1_000_000_000.0)
        while context.pointee.count.load(ordering: .acquiring) < targetCallbacks {
            if clock_gettime_nsec_np(CLOCK_UPTIME_RAW) >= deadlineNs {
                break
            }
            usleep(5_000)
        }

        let stopNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        _ = AudioOutputUnitStop(unit)
        let stoppedNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

        let captured = min(context.pointee.count.load(ordering: .acquiring), targetCallbacks)
        var deltasMs: [Double] = []
        if captured > 1 {
            deltasMs.reserveCapacity(captured - 1)
            for i in 1..<captured {
                let dt = context.pointee.timestamps[i] &- context.pointee.timestamps[i - 1]
                deltasMs.append(Double(dt) / 1_000_000.0)
            }
        }

        let nominalPeriodMs = (Double(bufferFrames) / sampleRate) * 1000.0
        let jittersMs = deltasMs.map { abs($0 - nominalPeriodMs) }

        return AudioUnitJitterReport(
            scope: scopeLabel,
            deviceName: name,
            requestedBufferFrames: requestedBufferFrames,
            available: captured > 0,
            startDurationMs: Double(startedNs &- startNs) / 1_000_000.0,
            stopDurationMs: Double(stoppedNs &- stopNs) / 1_000_000.0,
            sampleRateHz: sampleRate,
            bufferFrameSizeFrames: bufferFrames,
            nominalCallbackPeriodMs: nominalPeriodMs,
            callbackCount: captured,
            p50DeltaMs: BenchmarkMath.percentile(deltasMs, 0.50),
            p95DeltaMs: BenchmarkMath.percentile(deltasMs, 0.95),
            maxDeltaMs: deltasMs.max(),
            p95JitterMs: BenchmarkMath.percentile(jittersMs, 0.95),
            maxJitterMs: jittersMs.max(),
            errorMessage: captured == 0 ? "Timed out waiting for AudioUnit callbacks (check microphone TCC permission if input)" : nil
        )
    }

    private static func probeAudioUnitLatencySeconds(deviceID: AudioDeviceID, isInput: Bool) -> Double? {
        guard let unit = createConfiguredHALUnit(deviceID: deviceID, isInput: isInput) else { return nil }
        defer {
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        guard AudioUnitInitialize(unit) == noErr else { return nil }
        var latency: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioUnitGetProperty(
            unit,
            kAudioUnitProperty_Latency,
            kAudioUnitScope_Global,
            0,
            &latency,
            &size
        )
        return status == noErr ? latency : nil
    }

    private static func createConfiguredHALUnit(deviceID: AudioDeviceID, isInput: Bool) -> AudioComponentInstance? {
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

        var inFlag: UInt32 = isInput ? 1 : 0
        var outFlag: UInt32 = isInput ? 0 : 1
        var dev = deviceID
        let ok = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &inFlag, UInt32(MemoryLayout<UInt32>.size)) == noErr
            && AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &outFlag, UInt32(MemoryLayout<UInt32>.size)) == noErr
            && AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr
        guard ok else {
            AudioComponentInstanceDispose(unit)
            return nil
        }
        return unit
    }

    private static func streamLatencyFrames(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr, dataSize > 0 else {
            return 0
        }
        let count = Int(dataSize) / MemoryLayout<AudioStreamID>.stride
        var streamIDs = Array(repeating: AudioStreamID(0), count: count)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &streamIDs) == noErr else {
            return 0
        }
        var maxLatency: UInt32 = 0
        for streamID in streamIDs {
            if let lat = uint32Property(streamID, selector: kAudioStreamPropertyLatency, scope: kAudioObjectPropertyScopeGlobal) {
                maxLatency = max(maxLatency, lat)
            }
        }
        return maxLatency
    }

    private static func bufferFrameSizeRange(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> (min: UInt32, max: UInt32) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSizeRange,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var range = AudioValueRange(mMinimum: 0, mMaximum: 0)
        var size = UInt32(MemoryLayout<AudioValueRange>.size)
        if AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &range) == noErr {
            return (UInt32(max(0, range.mMinimum)), UInt32(max(0, range.mMaximum)))
        }
        address.mScope = kAudioObjectPropertyScopeGlobal
        if AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &range) == noErr {
            return (UInt32(max(0, range.mMinimum)), UInt32(max(0, range.mMaximum)))
        }
        return (0, 0)
    }

    private static func channelCount(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let ptr = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { ptr.deallocate() }
        var mutableSize = size
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &mutableSize, ptr) == noErr else { return 0 }
        let abl = UnsafeMutableAudioBufferListPointer(ptr.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        var cfStr: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &cfStr) { ptr in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let cfStr else { return nil }
        return cfStr.takeRetainedValue() as String
    }

    private static func uint32Property(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func float64Property(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    private static func transportName(_ value: UInt32) -> String {
        switch value {
        case kAudioDeviceTransportTypeBuiltIn: return "BuiltIn"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeHDMI: return "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeBluetooth: return "Bluetooth"
        case kAudioDeviceTransportTypeBluetoothLE: return "BluetoothLE"
        case kAudioDeviceTransportTypeAggregate: return "Aggregate"
        case kAudioDeviceTransportTypeVirtual: return "Virtual"
        case kAudioDeviceTransportTypePCI: return "PCI"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt"
        case kAudioDeviceTransportTypeContinuityCaptureWired, kAudioDeviceTransportTypeContinuityCaptureWireless:
            return "Continuity"
        default: return String(format: "0x%08x", value)
        }
    }
}

private struct JitterCaptureContext: ~Copyable {
    let capacity: Int
    let count: Atomic<Int>
    let timestamps: UnsafeMutablePointer<UInt64>
    let scratchBufferList: UnsafeMutablePointer<AudioBufferList>
    let scratchData: UnsafeMutableRawPointer
    let channels: Int
    let maxFrames: UInt32

    static func allocate(capacity: Int, channels: Int, maxFrames: UInt32) -> UnsafeMutablePointer<JitterCaptureContext> {
        let ts = UnsafeMutablePointer<UInt64>.allocate(capacity: capacity)
        ts.initialize(repeating: 0, count: capacity)

        let bytes = Int(maxFrames) * channels * MemoryLayout<Float32>.size
        let data = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: MemoryLayout<Float32>.alignment)
        let abl = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: 1)
        abl.pointee.mNumberBuffers = 1
        abl.pointee.mBuffers.mNumberChannels = UInt32(channels)
        abl.pointee.mBuffers.mDataByteSize = UInt32(bytes)
        abl.pointee.mBuffers.mData = data

        let ptr = UnsafeMutablePointer<JitterCaptureContext>.allocate(capacity: 1)
        ptr.initialize(to: JitterCaptureContext(
            capacity: capacity,
            count: Atomic<Int>(0),
            timestamps: ts,
            scratchBufferList: abl,
            scratchData: data,
            channels: channels,
            maxFrames: maxFrames
        ))
        return ptr
    }

    static func deallocate(_ ptr: UnsafeMutablePointer<JitterCaptureContext>) {
        ptr.pointee.timestamps.deallocate()
        ptr.pointee.scratchData.deallocate()
        ptr.pointee.scratchBufferList.deallocate()
        ptr.deinitialize(count: 1)
        ptr.deallocate()
    }
}

private let halOutputSilenceJitterCallback: AURenderCallback = { refCon, flags, _, _, _, data in
    let ctx = refCon.assumingMemoryBound(to: JitterCaptureContext.self)
    let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    let idx = ctx.pointee.count.load(ordering: .relaxed)
    if idx < ctx.pointee.capacity {
        ctx.pointee.timestamps[idx] = now
        ctx.pointee.count.store(idx + 1, ordering: .releasing)
    }
    if let data {
        let abl = UnsafeMutableAudioBufferListPointer(data)
        for i in 0..<abl.count {
            if let buf = abl[i].mData {
                memset(buf, 0, Int(abl[i].mDataByteSize))
            }
        }
    }
    flags.pointee.insert(.unitRenderAction_OutputIsSilence)
    return noErr
}

private let halInputJitterCallback: AURenderCallback = { refCon, _, _, _, _, _ in
    let ctx = refCon.assumingMemoryBound(to: JitterCaptureContext.self)
    let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    let idx = ctx.pointee.count.load(ordering: .relaxed)
    if idx < ctx.pointee.capacity {
        ctx.pointee.timestamps[idx] = now
        ctx.pointee.count.store(idx + 1, ordering: .releasing)
    }
    return noErr
}
#endif
