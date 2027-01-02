#if os(macOS)
import Foundation
import CoreAudio

public struct CoreAudioDeviceInfo: Identifiable, Hashable, Sendable {
    public let id: AudioDeviceID
    public let uid: String
    public let name: String
    public let hasInput: Bool
    public let hasOutput: Bool

    public init(id: AudioDeviceID, uid: String, name: String, hasInput: Bool, hasOutput: Bool) {
        self.id = id
        self.uid = uid
        self.name = name
        self.hasInput = hasInput
        self.hasOutput = hasOutput
    }
}

public struct AudioHardwareLatencyInfo: Sendable, Equatable {
    public let deviceID: AudioDeviceID
    public let sampleRate: Double
    public let channelCount: Int
    public let deviceLatencyFrames: UInt32
    public let streamLatencyFrames: UInt32
    public let safetyOffsetFrames: UInt32
    public let bufferFrameSizeFrames: UInt32
    public let minBufferFrameSize: UInt32
    public let maxBufferFrameSize: UInt32
    public let transportType: UInt32
    public let isBluetooth: Bool
    public let totalHardwareLatencySeconds: TimeInterval

    public init(
        deviceID: AudioDeviceID,
        sampleRate: Double,
        channelCount: Int,
        deviceLatencyFrames: UInt32,
        streamLatencyFrames: UInt32,
        safetyOffsetFrames: UInt32,
        bufferFrameSizeFrames: UInt32,
        minBufferFrameSize: UInt32,
        maxBufferFrameSize: UInt32,
        transportType: UInt32,
        isBluetooth: Bool,
        totalHardwareLatencySeconds: TimeInterval
    ) {
        self.deviceID = deviceID
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.deviceLatencyFrames = deviceLatencyFrames
        self.streamLatencyFrames = streamLatencyFrames
        self.safetyOffsetFrames = safetyOffsetFrames
        self.bufferFrameSizeFrames = bufferFrameSizeFrames
        self.minBufferFrameSize = minBufferFrameSize
        self.maxBufferFrameSize = maxBufferFrameSize
        self.transportType = transportType
        self.isBluetooth = isBluetooth
        self.totalHardwareLatencySeconds = totalHardwareLatencySeconds
    }

    public static func computeTotalLatencySeconds(
        deviceLatencyFrames: UInt32,
        streamLatencyFrames: UInt32,
        safetyOffsetFrames: UInt32,
        bufferFrameSizeFrames: UInt32,
        sampleRate: Double
    ) -> TimeInterval {
        guard sampleRate.isFinite, sampleRate > 0 else { return 0 }
        let totalFrames =
            UInt64(deviceLatencyFrames) +
            UInt64(streamLatencyFrames) +
            UInt64(safetyOffsetFrames) +
            UInt64(bufferFrameSizeFrames)
        return Double(totalFrames) / sampleRate
    }
}

public enum CoreAudioDevices {
    private static func getStringProperty(objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(objectID, &address, 0, nil, &dataSize)
        guard status == noErr, dataSize > 0 else { return nil }

        var cfString: Unmanaged<CFString>?
        status = withUnsafeMutablePointer(to: &cfString) { pointer in
            AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, pointer)
        }
        guard status == noErr, let cfString else { return nil }
        return cfString.takeRetainedValue() as String
    }

    private static func getUInt32Property(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var dataSize = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &value)
        guard status == noErr else { return nil }
        return value
    }

    private static func getFloat64Property(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> Double? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Float64 = 0
        var dataSize = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &dataSize, &value)
        guard status == noErr else { return nil }
        return value
    }

    private static func channelCount(deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize)
        guard status == noErr, dataSize > 0 else { return 0 }

        let bufferListPointer = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { bufferListPointer.deallocate() }

        var mutableSize = dataSize
        let status2 = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &mutableSize, bufferListPointer)
        guard status2 == noErr else { return 0 }

        let ablPtr = bufferListPointer.assumingMemoryBound(to: AudioBufferList.self)
        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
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

        let streamCount = Int(dataSize) / MemoryLayout<AudioStreamID>.stride
        var streamIDs = Array(repeating: AudioStreamID(0), count: streamCount)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &streamIDs) == noErr else {
            return 0
        }

        var maxLatency: UInt32 = 0
        for streamID in streamIDs {
            if let streamLatency = getUInt32Property(
                objectID: streamID,
                selector: kAudioStreamPropertyLatency,
                scope: kAudioObjectPropertyScopeGlobal
            ) {
                maxLatency = max(maxLatency, streamLatency)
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
        var dataSize = UInt32(MemoryLayout<AudioValueRange>.size)
        if AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &range) == noErr {
            let minVal = range.mMinimum.isFinite && range.mMinimum >= 0 ? UInt32(range.mMinimum) : 0
            let maxVal = range.mMaximum.isFinite && range.mMaximum >= 0 ? UInt32(range.mMaximum) : 0
            return (minVal, maxVal)
        }
        address.mScope = kAudioObjectPropertyScopeGlobal
        if AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &range) == noErr {
            let minVal = range.mMinimum.isFinite && range.mMinimum >= 0 ? UInt32(range.mMinimum) : 0
            let maxVal = range.mMaximum.isFinite && range.mMaximum >= 0 ? UInt32(range.mMaximum) : 0
            return (minVal, maxVal)
        }
        return (0, 0)
    }

    public static func defaultInputDeviceID() -> AudioDeviceID? {
        defaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice)
    }

    public static func defaultOutputDeviceID() -> AudioDeviceID? {
        defaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice)
    }

    private static func defaultDeviceID(selector: AudioObjectPropertySelector) -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &dataSize,
            &deviceID
        )
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        return deviceID
    }

    public static func transportType(for deviceID: AudioDeviceID) -> UInt32 {
        guard deviceID != AudioDeviceID(kAudioObjectUnknown) else { return 0 }
        return getUInt32Property(
            objectID: deviceID,
            selector: kAudioDevicePropertyTransportType,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? 0
    }

    public static func isBluetoothTransport(_ transportType: UInt32) -> Bool {
        transportType == kAudioDeviceTransportTypeBluetooth ||
            transportType == kAudioDeviceTransportTypeBluetoothLE
    }

    public static func isBluetoothDevice(_ deviceID: AudioDeviceID) -> Bool {
        isBluetoothTransport(transportType(for: deviceID))
    }

    public static func latencyInfo(for deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> AudioHardwareLatencyInfo? {
        guard deviceID != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        let channels = channelCount(deviceID: deviceID, scope: scope)
        guard channels > 0 else { return nil }

        guard let sampleRate = getFloat64Property(
            objectID: deviceID,
            selector: kAudioDevicePropertyNominalSampleRate,
            scope: scope
        ) ?? getFloat64Property(
            objectID: deviceID,
            selector: kAudioDevicePropertyNominalSampleRate,
            scope: kAudioObjectPropertyScopeGlobal
        ), sampleRate.isFinite, sampleRate > 0 else {
            return nil
        }

        let deviceLatencyFrames = getUInt32Property(
            objectID: deviceID,
            selector: kAudioDevicePropertyLatency,
            scope: scope
        ) ?? 0
        let streamLatency = streamLatencyFrames(deviceID: deviceID, scope: scope)
        let safetyOffsetFrames = getUInt32Property(
            objectID: deviceID,
            selector: kAudioDevicePropertySafetyOffset,
            scope: scope
        ) ?? 0
        let bufferFrameSizeFrames = getUInt32Property(
            objectID: deviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            scope: scope
        ) ?? getUInt32Property(
            objectID: deviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? 0
        let frameRange = bufferFrameSizeRange(deviceID: deviceID, scope: scope)
        let transport = transportType(for: deviceID)
        let isBT = isBluetoothTransport(transport)
        let totalSeconds = AudioHardwareLatencyInfo.computeTotalLatencySeconds(
            deviceLatencyFrames: deviceLatencyFrames,
            streamLatencyFrames: streamLatency,
            safetyOffsetFrames: safetyOffsetFrames,
            bufferFrameSizeFrames: bufferFrameSizeFrames,
            sampleRate: sampleRate
        )

        return AudioHardwareLatencyInfo(
            deviceID: deviceID,
            sampleRate: sampleRate,
            channelCount: channels,
            deviceLatencyFrames: deviceLatencyFrames,
            streamLatencyFrames: streamLatency,
            safetyOffsetFrames: safetyOffsetFrames,
            bufferFrameSizeFrames: bufferFrameSizeFrames,
            minBufferFrameSize: frameRange.min,
            maxBufferFrameSize: frameRange.max,
            transportType: transport,
            isBluetooth: isBT,
            totalHardwareLatencySeconds: totalSeconds
        )
    }

    @discardableResult
    public static func setBufferFrameSize(_ frames: UInt32, on deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> UInt32 {
        guard deviceID != AudioDeviceID(kAudioObjectUnknown), frames > 0 else { return 0 }

        let range = bufferFrameSizeRange(deviceID: deviceID, scope: scope)
        var targetFrames = frames
        if range.max > 0 && range.min <= range.max {
            targetFrames = min(max(frames, max(range.min, 1)), range.max)
        }

        let size = UInt32(MemoryLayout<UInt32>.size)
        var scopedAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )

        var value = targetFrames
        var setStatus = AudioObjectSetPropertyData(deviceID, &scopedAddress, 0, nil, size, &value)
        if setStatus != noErr {
            var globalAddress = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyBufferFrameSize,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            value = targetFrames
            setStatus = AudioObjectSetPropertyData(deviceID, &globalAddress, 0, nil, size, &value)
        }

        guard setStatus == noErr else { return 0 }
        return getUInt32Property(
            objectID: deviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            scope: scope
        ) ?? getUInt32Property(
            objectID: deviceID,
            selector: kAudioDevicePropertyBufferFrameSize,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? 0
    }

    public static func clearSystemPowerSavingHint() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyPowerHint,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var hint = AudioHardwarePowerHint.none.rawValue
        _ = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            UInt32(MemoryLayout<UInt32>.size),
            &hint
        )
    }

    static func isPrivateAggregateDevice(deviceID: AudioDeviceID, uid: String, name: String, hasInput: Bool, hasOutput: Bool) -> Bool {
        if !hasInput && !hasOutput {
            return true
        }
        if uid.contains("AUVPAggregate") || uid.contains("VPIOAggregate") ||
            name.contains("AUVPAggregate") || name.contains("VPIOAggregate") {
            return true
        }
        let isHidden = getUInt32Property(
            objectID: deviceID,
            selector: kAudioDevicePropertyIsHidden,
            scope: kAudioObjectPropertyScopeGlobal
        ) == 1
        if isHidden && transportType(for: deviceID) == kAudioDeviceTransportTypeAggregate {
            return true
        }
        return false
    }

    public static func listDevices(excludingPrivateAggregates: Bool = true) -> [CoreAudioDeviceInfo] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize)
        guard status == noErr else { return [] }

        let deviceCount = Int(dataSize) / MemoryLayout<AudioDeviceID>.stride
        var deviceIDs = Array(repeating: AudioDeviceID(0), count: deviceCount)
        status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &deviceIDs)
        guard status == noErr else { return [] }

        return deviceIDs.compactMap { deviceID in
            guard let uid = getStringProperty(objectID: deviceID, selector: kAudioDevicePropertyDeviceUID),
                  let name = getStringProperty(objectID: deviceID, selector: kAudioObjectPropertyName) else {
                return nil
            }

            let hasInput = channelCount(deviceID: deviceID, scope: kAudioDevicePropertyScopeInput) > 0
            let hasOutput = channelCount(deviceID: deviceID, scope: kAudioDevicePropertyScopeOutput) > 0

            if excludingPrivateAggregates && isPrivateAggregateDevice(
                deviceID: deviceID,
                uid: uid,
                name: name,
                hasInput: hasInput,
                hasOutput: hasOutput
            ) {
                return nil
            }

            return CoreAudioDeviceInfo(id: deviceID, uid: uid, name: name, hasInput: hasInput, hasOutput: hasOutput)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public static func listInputDevices() -> [CoreAudioDeviceInfo] {
        listDevices().filter { $0.hasInput }
    }

    public static func listOutputDevices() -> [CoreAudioDeviceInfo] {
        listDevices().filter { $0.hasOutput }
    }

    public static func preferredNonBluetoothInputDevice(excludingDeviceID: AudioDeviceID? = nil) -> CoreAudioDeviceInfo? {
        let defaultID = defaultInputDeviceID()
        let candidates = listInputDevices().filter { device in
            if let excludingDeviceID, device.id == excludingDeviceID {
                return false
            }
            return !isBluetoothDevice(device.id)
        }
        guard !candidates.isEmpty else { return nil }

        return candidates.min { lhs, rhs in
            let lhsRank = inputPreferenceRank(deviceID: lhs.id, defaultID: defaultID)
            let rhsRank = inputPreferenceRank(deviceID: rhs.id, defaultID: defaultID)
            if lhsRank != rhsRank {
                return lhsRank < rhsRank
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private static func inputPreferenceRank(deviceID: AudioDeviceID, defaultID: AudioDeviceID?) -> Int {
        if let defaultID, deviceID == defaultID {
            return 0
        }
        switch transportType(for: deviceID) {
        case kAudioDeviceTransportTypeBuiltIn:
            return 1
        case kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeThunderbolt, kAudioDeviceTransportTypePCI:
            return 2
        case kAudioDeviceTransportTypeVirtual,
             kAudioDeviceTransportTypeContinuityCaptureWired,
             kAudioDeviceTransportTypeContinuityCaptureWireless:
            return 4
        default:
            return 3
        }
    }

    public static func deviceID(forUID uid: String) -> AudioDeviceID? {
        guard !uid.isEmpty else { return nil }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var uidCF: CFString = uid as CFString
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var dataSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = withUnsafePointer(to: &uidCF) { uidPtr in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                UInt32(MemoryLayout<CFString>.size),
                uidPtr,
                &dataSize,
                &deviceID
            )
        }
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        return deviceID
    }
}
#endif
