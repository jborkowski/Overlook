import Foundation
#if os(macOS)
import CoreAudio
import Darwin
import OverlookWebRTCBridge
#endif
#if canImport(AVFoundation)
import AVFoundation
#endif
#if canImport(WebRTC)
@preconcurrency import WebRTC
#elseif canImport(LiveKitWebRTC)
@preconcurrency import LiveKitWebRTC
#endif
import OverlookDevice

#if os(iOS) || os(visionOS)
public enum WebRTCAudioRouting {
    internal static func shouldEnableBluetoothHFP(
        activePreferredInputPortType: AVAudioSession.Port?,
        availableInputPortTypes: [AVAudioSession.Port]
    ) -> Bool {
        activePreferredInputPortType == .bluetoothHFP
            || (!availableInputPortTypes.isEmpty && !availableInputPortTypes.contains { $0 != .bluetoothHFP })
    }

    public static func setPreferredInput(_ input: AVAudioSessionPortDescription?) throws {
        let session = AVAudioSession.sharedInstance()
        #if canImport(WebRTC) || canImport(LiveKitWebRTC)
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.lockForConfiguration()
        defer { rtcSession.unlockForConfiguration() }
        if let input {
            try rtcSession.setPreferredInput(input)
        } else {
            // WebRTC's proxy takes a nonnull port; clearing the preference requires nil.
            try session.setPreferredInput(nil)
        }
        #else
        try session.setPreferredInput(input)
        #endif
    }
}
#endif

#if os(macOS)
private final class AudioPropertyListenerContext: @unchecked Sendable {
    weak var manager: WebRTCManager?

    init(manager: WebRTCManager) {
        self.manager = manager
    }
}

private func overlookHALPropertyListenerProc(
    _ objectID: AudioObjectID,
    _ numberAddresses: UInt32,
    _ addresses: UnsafePointer<AudioObjectPropertyAddress>,
    _ clientData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let clientData else { return noErr }
    let context = Unmanaged<AudioPropertyListenerContext>.fromOpaque(clientData).takeUnretainedValue()
    let count = Int(numberAddresses)
    var isServiceRestart = false
    for index in 0..<count {
        if addresses[index].mSelector == kAudioHardwarePropertyServiceRestarted {
            isServiceRestart = true
            break
        }
    }
    DispatchQueue.main.async {
        context.manager?.handleHALPropertyChange(objectID: objectID, isServiceRestart: isServiceRestart)
    }
    return noErr
}
#endif

#if canImport(WebRTC) || canImport(LiveKitWebRTC)
extension WebRTCManager {
#if os(macOS)
    private static var systemHALListenerSelectors: [AudioObjectPropertySelector] {
        [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultInputDevice,
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioHardwarePropertyServiceRestarted,
        ]
    }

    private static var deviceHALListenerSelectors: [AudioObjectPropertySelector] {
        [
            kAudioDevicePropertyNominalSampleRate,
            kAudioDevicePropertyDeviceIsAlive,
        ]
    }

    func startAudioDeviceChangeMonitoring() {
        guard audioPropertyListenerContext == nil else {
            updateObservedAudioDeviceListeners()
            return
        }

        let context = AudioPropertyListenerContext(manager: self)
        let rawContext = Unmanaged.passRetained(context).toOpaque()
        audioPropertyListenerContext = rawContext

        for selector in Self.systemHALListenerSelectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectAddPropertyListener(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                overlookHALPropertyListenerProc,
                rawContext
            )
        }

        updateObservedAudioDeviceListeners()
    }

    func stopAudioDeviceChangeMonitoring() {
        audioDeviceChangeDebounceTask?.cancel()
        audioDeviceChangeDebounceTask = nil
        audioHotSwapFallbackTask?.cancel()
        audioHotSwapFallbackTask = nil

        guard let rawContext = audioPropertyListenerContext else { return }

        for deviceID in observedAudioDeviceIDs {
            removeDeviceListeners(for: deviceID, rawContext: rawContext)
        }
        observedAudioDeviceIDs.removeAll()

        for selector in Self.systemHALListenerSelectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListener(
                AudioObjectID(kAudioObjectSystemObject),
                &address,
                overlookHALPropertyListenerProc,
                rawContext
            )
        }

        audioPropertyListenerContext = nil
        Unmanaged<AudioPropertyListenerContext>.fromOpaque(rawContext).release()
    }

    private func updateObservedAudioDeviceListeners() {
        guard let rawContext = audioPropertyListenerContext else { return }

        var desiredIDs = Set<AudioDeviceID>()
        if let customAudioDevice {
            let activeIn = customAudioDevice.activeInputDeviceID
            if activeIn != AudioDeviceID(kAudioObjectUnknown) {
                desiredIDs.insert(activeIn)
            }
            let activeOut = customAudioDevice.activeOutputDeviceID
            if activeOut != AudioDeviceID(kAudioObjectUnknown) {
                desiredIDs.insert(activeOut)
            }
        }
        if desiredIDs.isEmpty {
            let rawInput = audioDefaults.string(forKey: audioInputDeviceUIDDefaultsKey) ?? ""
            let rawOutput = audioDefaults.string(forKey: audioOutputDeviceUIDDefaultsKey) ?? ""
            if let inID = rawInput.isEmpty ? CoreAudioDevices.defaultInputDeviceID() : CoreAudioDevices.deviceID(forUID: rawInput) {
                desiredIDs.insert(inID)
            }
            if let outID = rawOutput.isEmpty ? CoreAudioDevices.defaultOutputDeviceID() : CoreAudioDevices.deviceID(forUID: rawOutput) {
                desiredIDs.insert(outID)
            }
        }

        for removed in observedAudioDeviceIDs.subtracting(desiredIDs) {
            removeDeviceListeners(for: removed, rawContext: rawContext)
        }
        for added in desiredIDs.subtracting(observedAudioDeviceIDs) {
            addDeviceListeners(for: added, rawContext: rawContext)
        }
        observedAudioDeviceIDs = desiredIDs
    }

    private func addDeviceListeners(for deviceID: AudioDeviceID, rawContext: UnsafeMutableRawPointer) {
        for selector in Self.deviceHALListenerSelectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectAddPropertyListener(deviceID, &address, overlookHALPropertyListenerProc, rawContext)
        }
    }

    private func removeDeviceListeners(for deviceID: AudioDeviceID, rawContext: UnsafeMutableRawPointer) {
        for selector in Self.deviceHALListenerSelectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            _ = AudioObjectRemovePropertyListener(deviceID, &address, overlookHALPropertyListenerProc, rawContext)
        }
    }

    fileprivate func handleHALPropertyChange(objectID: AudioObjectID, isServiceRestart: Bool) {
        guard peerConnection != nil else { return }

        if isServiceRestart {
            audioDeviceChangeDebounceTask?.cancel()
            audioDeviceChangeDebounceTask = nil
            if let customAudioDevice {
                customAudioDevice.handleCoreAudioServiceRestarted()
                updateObservedAudioDeviceListeners()
                refreshAudioHardwareTelemetry()
            } else if audioEnabled || micEnabled, let device = lastConnectedDevice {
                scheduleAudioHotSwapFallback(for: device)
            }
            return
        }

        audioDeviceChangeDebounceTask?.cancel()
        audioDeviceChangeDebounceTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
            self?.handleDebouncedAudioDeviceChange(triggerObjectID: objectID)
        }
    }

    private func handleDebouncedAudioDeviceChange(triggerObjectID: AudioObjectID) {
        guard peerConnection != nil, !isStreamPausedForBackground else { return }
        updateObservedAudioDeviceListeners()

        let rawInput = audioDefaults.string(forKey: audioInputDeviceUIDDefaultsKey) ?? ""
        let rawOutput = audioDefaults.string(forKey: audioOutputDeviceUIDDefaultsKey) ?? ""
        let isMicActive = micEnabled || preferredAudio.microphone
        let resolved = resolveMacOSAudioDeviceUIDs(
            rawInputUID: rawInput,
            rawOutputUID: rawOutput,
            isMicRequested: isMicActive
        )
        applyBluetoothHFPNotice(isHFPActive: resolved.isBluetoothHFPActive && isMicActive)

        if let customAudioDevice {
            if configuredAudioDeviceUIDs?.input != resolved.inputUID ||
                configuredAudioDeviceUIDs?.output != resolved.outputUID {
                let ok = customAudioDevice.reconfigureDevices(
                    inputUID: resolved.inputUID.isEmpty ? nil : resolved.inputUID,
                    outputUID: resolved.outputUID.isEmpty ? nil : resolved.outputUID
                )
                configuredAudioDeviceUIDs = (resolved.inputUID, resolved.outputUID)
                updateObservedAudioDeviceListeners()
                refreshAudioHardwareTelemetry()
                if !ok, audioPeerConnection != nil, (audioEnabled || micEnabled), let device = lastConnectedDevice {
                    scheduleAudioHotSwapFallback(for: device)
                }
            } else {
                let changedID = triggerObjectID == AudioDeviceID(kAudioObjectSystemObject)
                    ? AudioDeviceID(kAudioObjectUnknown)
                    : triggerObjectID
                customAudioDevice.handleDevicePropertyChanged(changedID)
                refreshAudioHardwareTelemetry()
            }
            return
        }

        refreshAudioHardwareTelemetry()
        let needsFactoryUpgrade = configuredAudioDeviceUIDs?.input != resolved.inputUID ||
            configuredAudioDeviceUIDs?.output != resolved.outputUID
        let missingSelectedInput = micEnabled && !resolved.inputUID.isEmpty && CoreAudioDevices.deviceID(forUID: resolved.inputUID) == nil
        let missingSelectedOutput = audioEnabled && !resolved.outputUID.isEmpty && CoreAudioDevices.deviceID(forUID: resolved.outputUID) == nil
        if (needsFactoryUpgrade || missingSelectedInput || missingSelectedOutput),
           audioPeerConnection != nil,
           (audioEnabled || micEnabled),
           let device = lastConnectedDevice {
            rebuildMacOSAudioFactoryIfNeeded(force: true)
            scheduleAudioHotSwapFallback(for: device)
        }
    }

    private func scheduleAudioHotSwapFallback(for device: KVMDevice) {
        audioHotSwapFallbackTask?.cancel()
        let generation = streamGeneration
        audioHotSwapFallbackTask = Task { @MainActor [weak self] in
            guard let self, self.streamGeneration == generation,
                  !self.isStreamPausedForBackground,
                  self.peerConnection != nil else { return }
            guard !self.updatingAudio else {
                self.audioNeedsReconcile = true
                return
            }
            self.updatingAudio = true
            defer {
                if self.streamGeneration == generation {
                    self.updatingAudio = false
                }
                self.audioHotSwapFallbackTask = nil
            }
            do {
                try await self.configureAudio(for: device)
            } catch is CancellationError {
                return
            } catch {
                if self.streamGeneration == generation {
                    self.audioFailed(error)
                }
            }
        }
    }

    func resolveMacOSAudioDeviceUIDs(
        rawInputUID: String,
        rawOutputUID: String,
        isMicRequested: Bool
    ) -> (inputUID: String, outputUID: String, isBluetoothHFPActive: Bool) {
        let outputID = rawOutputUID.isEmpty
            ? CoreAudioDevices.defaultOutputDeviceID()
            : CoreAudioDevices.deviceID(forUID: rawOutputUID)
        let inputID = rawInputUID.isEmpty
            ? CoreAudioDevices.defaultInputDeviceID()
            : CoreAudioDevices.deviceID(forUID: rawInputUID)

        let isOutputBT = outputID.map { CoreAudioDevices.isBluetoothDevice($0) } ?? false
        let isInputBT = inputID.map { CoreAudioDevices.isBluetoothDevice($0) } ?? false

        if isMicRequested && rawInputUID.isEmpty && preferNonBluetoothMicWhenBluetoothOutputActive && (isOutputBT || isInputBT) && isInputBT {
            if let nonBluetooth = CoreAudioDevices.preferredNonBluetoothInputDevice(excludingDeviceID: inputID) {
                return (nonBluetooth.uid, rawOutputUID, false)
            }
            return (rawInputUID, rawOutputUID, true)
        }

        return (rawInputUID, rawOutputUID, isMicRequested && isInputBT)
    }

    func rebuildMacOSAudioFactoryIfNeeded(force: Bool, isMicRequested: Bool? = nil) {
        let rawInput = audioDefaults.string(forKey: audioInputDeviceUIDDefaultsKey) ?? ""
        let rawOutput = audioDefaults.string(forKey: audioOutputDeviceUIDDefaultsKey) ?? ""
        let micActive = isMicRequested ?? (micEnabled || preferredAudio.microphone)
        let resolved = resolveMacOSAudioDeviceUIDs(
            rawInputUID: rawInput,
            rawOutputUID: rawOutput,
            isMicRequested: micActive
        )

        let needsRebuild = force
            || factory == nil
            || configuredAudioDeviceUIDs?.input != resolved.inputUID
            || configuredAudioDeviceUIDs?.output != resolved.outputUID
            || configuredCustomAudioDeviceForSystemDefault != useCustomAudioDeviceForSystemDefault

        if needsRebuild {
            if let priorDevice = customAudioDevice {
                _ = priorDevice.terminateDevice()
                customAudioDevice = nil
            }
            let effectiveMode = AudioCapturePipelineFactory.effectiveNoiseCancellationMode(
                preferredAudio.noiseCancellationMode,
                flags: featureFlags
            )
            let needsCaptureProcessor = effectiveMode.usesSoundIsolation
                || featureFlags.codeVADActivityMonitor
                || featureFlags.codeVADSilenceGate
            let useCustomAudioDevice = useCustomAudioDeviceForSystemDefault
                || !(resolved.inputUID.isEmpty && resolved.outputUID.isEmpty)
                || needsCaptureProcessor
            let audioDevice: WebRTCAudioDevice? = useCustomAudioDevice
                ? WebRTCAudioDevice(
                    inputDeviceUID: resolved.inputUID,
                    outputDeviceUID: resolved.outputUID,
                    noiseCancellationMode: preferredAudio.noiseCancellationMode,
                    featureFlags: featureFlags
                )
                : nil
            audioDevice?.onTelemetryChanged = { [weak self] in
                Task { @MainActor [weak self] in
                    self?.refreshAudioHardwareTelemetry()
                }
            }
            customAudioDevice = audioDevice
            factory = WebRTCFactoryBuilder.makeFactory(with: audioDevice)
            configuredAudioDeviceUIDs = (resolved.inputUID, resolved.outputUID)
            configuredCustomAudioDeviceForSystemDefault = useCustomAudioDeviceForSystemDefault
            updateObservedAudioDeviceListeners()
        }

        applyBluetoothHFPNotice(isHFPActive: resolved.isBluetoothHFPActive && micActive)
        refreshAudioHardwareTelemetry()
    }

    private func applyBluetoothHFPNotice(isHFPActive: Bool) {
        var telemetry = audioTelemetry
        telemetry.isBluetoothHFPActive = isHFPActive
        if telemetry != audioTelemetry {
            audioTelemetry = telemetry
        }

        let hfpNotice = "Bluetooth HFP microphone active (8/16 kHz mono). Select a wired or built-in mic for 48 kHz stereo audio."
        if isHFPActive {
            if audioNotice == nil {
                audioNotice = hfpNotice
            }
        } else if audioNotice == hfpNotice {
            audioNotice = nil
        }
    }
#endif

    public func applyAudioDeviceSelection(
        inputUID: String?,
        outputUID: String?,
        preferNonBluetoothMic: Bool = true
    ) {
        preferNonBluetoothMicWhenBluetoothOutputActive = preferNonBluetoothMic
#if os(macOS)
        let normalizedInput = inputUID ?? ""
        let normalizedOutput = outputUID ?? ""
        audioDefaults.set(normalizedInput, forKey: audioInputDeviceUIDDefaultsKey)
        audioDefaults.set(normalizedOutput, forKey: audioOutputDeviceUIDDefaultsKey)

        let micActive = micEnabled || preferredAudio.microphone
        let resolved = resolveMacOSAudioDeviceUIDs(
            rawInputUID: normalizedInput,
            rawOutputUID: normalizedOutput,
            isMicRequested: micActive
        )
        applyBluetoothHFPNotice(isHFPActive: resolved.isBluetoothHFPActive && micActive)

        let shouldUseCustom = useCustomAudioDeviceForSystemDefault
            || !(resolved.inputUID.isEmpty && resolved.outputUID.isEmpty)

        if let customAudioDevice, shouldUseCustom {
            let ok = customAudioDevice.reconfigureDevices(
                inputUID: resolved.inputUID.isEmpty ? nil : resolved.inputUID,
                outputUID: resolved.outputUID.isEmpty ? nil : resolved.outputUID
            )
            configuredAudioDeviceUIDs = (resolved.inputUID, resolved.outputUID)
            updateObservedAudioDeviceListeners()
            refreshAudioHardwareTelemetry()
            if !ok, audioPeerConnection != nil, (audioEnabled || micEnabled), let device = lastConnectedDevice {
                scheduleAudioHotSwapFallback(for: device)
            }
            return
        }

        rebuildMacOSAudioFactoryIfNeeded(force: true, isMicRequested: micActive)
        if audioPeerConnection != nil, (audioEnabled || micEnabled), let device = lastConnectedDevice {
            scheduleAudioHotSwapFallback(for: device)
        }
#elseif os(iOS) || os(visionOS)
        let normalizedInput = inputUID?.isEmpty == true ? nil : inputUID
        persistedPreferredInputUID = normalizedInput
        if ownsNativeAudioSession && micEnabled {
            let session = AVAudioSession.sharedInstance()
            let port = normalizedInput.flatMap { uid in
                (session.availableInputs ?? []).first { $0.uid == uid }
            }
            do {
                try WebRTCAudioRouting.setPreferredInput(port)
            } catch {
                print("Failed to apply preferred input selection: \(error)")
            }
            configureNativeAudioSession(isRestart: false)
        }
        refreshAudioHardwareTelemetry()
#endif
    }

    func refreshAudioHardwareTelemetry() {
        var updated = audioTelemetry
#if os(macOS)
        let rawInput = audioDefaults.string(forKey: audioInputDeviceUIDDefaultsKey) ?? ""
        let rawOutput = audioDefaults.string(forKey: audioOutputDeviceUIDDefaultsKey) ?? ""
        let resolved = resolveMacOSAudioDeviceUIDs(
            rawInputUID: rawInput,
            rawOutputUID: rawOutput,
            isMicRequested: micEnabled || preferredAudio.microphone
        )

        let inID: AudioDeviceID? = {
            if let custom = customAudioDevice, custom.activeInputDeviceID != AudioDeviceID(kAudioObjectUnknown) {
                return custom.activeInputDeviceID
            }
            return resolved.inputUID.isEmpty
                ? CoreAudioDevices.defaultInputDeviceID()
                : CoreAudioDevices.deviceID(forUID: resolved.inputUID)
        }()
        let outID: AudioDeviceID? = {
            if let custom = customAudioDevice, custom.activeOutputDeviceID != AudioDeviceID(kAudioObjectUnknown) {
                return custom.activeOutputDeviceID
            }
            return resolved.outputUID.isEmpty
                ? CoreAudioDevices.defaultOutputDeviceID()
                : CoreAudioDevices.deviceID(forUID: resolved.outputUID)
        }()

        let inInfo = inID.flatMap { CoreAudioDevices.latencyInfo(for: $0, scope: kAudioDevicePropertyScopeInput) }
        let outInfo = outID.flatMap { CoreAudioDevices.latencyInfo(for: $0, scope: kAudioDevicePropertyScopeOutput) }

        if let customAudioDevice {
            updated.hardwareInputLatencyMs = customAudioDevice.isRecordingInitialized
                ? customAudioDevice.currentInputLatencySeconds * 1000.0
                : inInfo.map { $0.totalHardwareLatencySeconds * 1000.0 }
            updated.hardwareOutputLatencyMs = customAudioDevice.isPlayoutInitialized
                ? customAudioDevice.currentOutputLatencySeconds * 1000.0
                : outInfo.map { $0.totalHardwareLatencySeconds * 1000.0 }
            updated.ioBufferDurationMs = (customAudioDevice.isPlayoutInitialized || customAudioDevice.isRecordingInitialized)
                ? customAudioDevice.currentIOBufferDurationSeconds * 1000.0
                : outInfo.flatMap { $0.sampleRate > 0 ? (Double($0.bufferFrameSizeFrames) / $0.sampleRate) * 1000.0 : nil }
            updated.sampleRateHz = (customAudioDevice.isPlayoutInitialized || customAudioDevice.isRecordingInitialized)
                ? customAudioDevice.currentSampleRate
                : (outInfo?.sampleRate ?? inInfo?.sampleRate)
        } else {
            updated.hardwareInputLatencyMs = inInfo.map { $0.totalHardwareLatencySeconds * 1000.0 }
            updated.hardwareOutputLatencyMs = outInfo.map { $0.totalHardwareLatencySeconds * 1000.0 }
            if let outInfo, outInfo.sampleRate > 0 {
                updated.ioBufferDurationMs = (Double(outInfo.bufferFrameSizeFrames) / outInfo.sampleRate) * 1000.0
                updated.sampleRateHz = outInfo.sampleRate
            } else if let inInfo, inInfo.sampleRate > 0 {
                updated.ioBufferDurationMs = (Double(inInfo.bufferFrameSizeFrames) / inInfo.sampleRate) * 1000.0
                updated.sampleRateHz = inInfo.sampleRate
            }
        }

        let devices = CoreAudioDevices.listDevices()
        let outName = outID.flatMap { id in devices.first(where: { $0.id == id })?.name }
        let inName = inID.flatMap { id in devices.first(where: { $0.id == id })?.name }
        var routeParts: [String] = []
        if let outName { routeParts.append("Out: \(outName)") }
        if (micEnabled || preferredAudio.microphone), let inName { routeParts.append("In: \(inName)") }
        updated.activeRouteSummary = routeParts.isEmpty ? nil : routeParts.joined(separator: " | ")
        updated.isBluetoothHFPActive = resolved.isBluetoothHFPActive && (micEnabled || preferredAudio.microphone)
        let effectiveMode = AudioCapturePipelineFactory.effectiveNoiseCancellationMode(
            preferredAudio.noiseCancellationMode,
            flags: featureFlags
        )
        updated.micNoiseCancellationMode = effectiveMode.rawValue
        updated.micProcessingLatencyMs = customAudioDevice?.activeMicProcessingLatencyMs
        if (featureFlags.codeVADActivityMonitor || featureFlags.codeVADSilenceGate),
           let activity = customAudioDevice?.activeSpeechActivity {
            updated.speechProbability = activity.probability
            updated.isSpeechDetected = activity.isSpeech
        } else {
            updated.speechProbability = nil
            updated.isSpeechDetected = nil
        }
#elseif os(iOS) || os(visionOS)
        let rtcSession = RTCAudioSession.sharedInstance()
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute

        let sampleRate = rtcSession.sampleRate > 0 ? rtcSession.sampleRate : session.sampleRate
        let bufferDuration = rtcSession.ioBufferDuration > 0 ? rtcSession.ioBufferDuration : session.ioBufferDuration
        updated.sampleRateHz = sampleRate > 0 ? sampleRate : nil
        updated.ioBufferDurationMs = bufferDuration > 0 ? bufferDuration * 1000.0 : nil
        let inLatency = rtcSession.inputLatency > 0 ? rtcSession.inputLatency : session.inputLatency
        let outLatency = rtcSession.outputLatency > 0 ? rtcSession.outputLatency : session.outputLatency
        updated.hardwareInputLatencyMs = inLatency > 0 ? inLatency * 1000.0 : nil
        updated.hardwareOutputLatencyMs = outLatency > 0 ? outLatency * 1000.0 : nil

        let outPorts = route.outputs.map(\.portName).joined(separator: ", ")
        let inPorts = route.inputs.map(\.portName).joined(separator: ", ")
        var parts: [String] = []
        if !outPorts.isEmpty { parts.append("Out: \(outPorts)") }
        if micEnabled && !inPorts.isEmpty { parts.append("In: \(inPorts)") }
        updated.activeRouteSummary = parts.isEmpty ? nil : parts.joined(separator: " | ")
        let hfpActive = micEnabled && (
            route.inputs.contains(where: { $0.portType == .bluetoothHFP }) ||
            route.outputs.contains(where: { $0.portType == .bluetoothHFP })
        )
        updated.isBluetoothHFPActive = hfpActive
        let effectiveMode = AudioCapturePipelineFactory.effectiveNoiseCancellationMode(
            preferredAudio.noiseCancellationMode,
            flags: featureFlags
        )
        updated.micNoiseCancellationMode = effectiveMode.rawValue
#if os(visionOS)
        updated.micProcessingLatencyMs = visionOSCapturePostProcessor.activeLatencyMs
        if (featureFlags.codeVADActivityMonitor || featureFlags.codeVADSilenceGate),
           let activity = visionOSCapturePostProcessor.latestSpeechActivity {
            updated.speechProbability = activity.probability
            updated.isSpeechDetected = activity.isSpeech
        } else {
            updated.speechProbability = nil
            updated.isSpeechDetected = nil
        }
#else
        updated.micProcessingLatencyMs = nil
        updated.speechProbability = nil
        updated.isSpeechDetected = nil
#endif
#endif
        if updated != audioTelemetry {
            audioTelemetry = updated
        }
    }

    private func isAudioTarget(_ device: KVMDevice) -> Bool {
        lastConnectedDevice?.matches(host: device.host, port: device.port) == true
    }

    public func selectAudioDevice(_ device: KVMDevice?) {
        guard let device, audioSettings.hasPendingChanges else { return }
        audioSettings.select(device)
    }

    public func audioPreferences(for device: KVMDevice?) -> ConnectionAudioPreferences {
        audioSettings.preferences(for: device)
    }

#if os(visionOS)
    func applyVisionOSNoiseCancellationMode(_ mode: MicrophoneNoiseCancellationMode) {
        let effectiveMode = AudioCapturePipelineFactory.effectiveNoiseCancellationMode(mode, flags: featureFlags)
        if let apm = visionOSAudioProcessingModule {
            let config = apm.config
            config.isNoiseSuppressionEnabled = (effectiveMode == .webrtcNS)
            apm.config = config
        }
        let flags = featureFlags
        let hasActivePipeline = AudioCapturePipelineFactory.effectiveNoiseCancellationMode(mode, flags: flags).usesSoundIsolation
            || flags.codeVADActivityMonitor
            || flags.codeVADSilenceGate
        if hasActivePipeline {
            visionOSCapturePostProcessor.configure { sampleRateHz, channels in
                guard channels == 1 else { return nil }
                return AudioCapturePipelineFactory.make(
                    mode: mode,
                    flags: flags,
                    sampleRate: Double(sampleRateHz)
                )
            }
        } else {
            visionOSCapturePostProcessor.configure(builder: nil)
        }
    }
#endif

    public func setFeatureFlags(_ flags: AudioFeatureFlags) {
        let normalized = AudioFeatureFlags(
            micNoiseCancellation: flags.micNoiseCancellation,
            codeVADActivityMonitor: flags.codeVADActivityMonitor,
            codeVADSilenceGate: flags.codeVADSilenceGate
        )
        let previous = featureFlags
        guard previous != normalized else { return }
        featureFlags = normalized
        normalized.save(in: audioDefaults)

        let prevEffectiveMode = AudioCapturePipelineFactory.effectiveNoiseCancellationMode(
            preferredAudio.noiseCancellationMode,
            flags: previous
        )
        let nextEffectiveMode = AudioCapturePipelineFactory.effectiveNoiseCancellationMode(
            preferredAudio.noiseCancellationMode,
            flags: normalized
        )
        let modeChanged = prevEffectiveMode != nextEffectiveMode
        let vadChanged = (previous.codeVADActivityMonitor != normalized.codeVADActivityMonitor)
            || (previous.codeVADSilenceGate != normalized.codeVADSilenceGate)

#if os(visionOS)
        if modeChanged || vadChanged {
            applyVisionOSNoiseCancellationMode(preferredAudio.noiseCancellationMode)
        }
        refreshAudioHardwareTelemetry()
#elseif os(macOS)
        let needsCustomForPipeline = (
            nextEffectiveMode.usesSoundIsolation
            || normalized.codeVADActivityMonitor
            || normalized.codeVADSilenceGate
        ) && customAudioDevice == nil
        if let customAudioDevice {
            customAudioDevice.setFeatureFlags(normalized)
        }
        refreshAudioHardwareTelemetry()
        let webrtcNSToggled = (prevEffectiveMode == .webrtcNS) != (nextEffectiveMode == .webrtcNS)
        if (webrtcNSToggled || needsCustomForPipeline),
           micEnabled,
           audioPeerConnection != nil,
           let device = lastConnectedDevice {
            if needsCustomForPipeline {
                rebuildMacOSAudioFactoryIfNeeded(force: true, isMicRequested: true)
            }
            scheduleAudioHotSwapFallback(for: device)
        }
#elseif os(iOS)
        let webrtcNSToggled = (prevEffectiveMode == .webrtcNS) != (nextEffectiveMode == .webrtcNS)
        refreshAudioHardwareTelemetry()
        if webrtcNSToggled,
           micEnabled,
           audioPeerConnection != nil,
           let device = lastConnectedDevice,
           !isStreamPausedForBackground {
            if updatingAudio {
                audioNeedsReconcile = true
                return
            }
            let generation = streamGeneration
            updatingAudio = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.streamGeneration == generation {
                        self.updatingAudio = false
                    }
                }
                do {
                    try await self.configureAudio(for: device)
                } catch is CancellationError {
                    return
                } catch {
                    if self.streamGeneration == generation {
                        self.audioFailed(error)
                    }
                }
            }
        }
#endif
    }

    public func setNoiseCancellationMode(_ mode: MicrophoneNoiseCancellationMode, for target: KVMDevice?) {
        let previousMode = audioPreferences(for: target).noiseCancellationMode
        audioSettings.update(for: target, noiseCancellationMode: mode)
        let isCurrentOrUnbound = target == nil || target.map(isAudioTarget) == true
        guard isCurrentOrUnbound else { return }

        let prevEffectiveMode = AudioCapturePipelineFactory.effectiveNoiseCancellationMode(previousMode, flags: featureFlags)
        let nextEffectiveMode = AudioCapturePipelineFactory.effectiveNoiseCancellationMode(mode, flags: featureFlags)

#if os(visionOS)
        applyVisionOSNoiseCancellationMode(mode)
        refreshAudioHardwareTelemetry()
#elseif os(macOS)
        let webrtcNSToggled = (prevEffectiveMode == .webrtcNS) != (nextEffectiveMode == .webrtcNS)
        let needsCustomForIsolation = nextEffectiveMode.usesSoundIsolation && customAudioDevice == nil
        if let customAudioDevice {
            customAudioDevice.setNoiseCancellationMode(mode)
        }
        refreshAudioHardwareTelemetry()
        if (webrtcNSToggled || needsCustomForIsolation),
           micEnabled,
           audioPeerConnection != nil,
           let device = lastConnectedDevice {
            if needsCustomForIsolation {
                rebuildMacOSAudioFactoryIfNeeded(force: true, isMicRequested: true)
            }
            scheduleAudioHotSwapFallback(for: device)
        }
#elseif os(iOS)
        let webrtcNSToggled = (prevEffectiveMode == .webrtcNS) != (nextEffectiveMode == .webrtcNS)
        refreshAudioHardwareTelemetry()
        if webrtcNSToggled,
           micEnabled,
           audioPeerConnection != nil,
           let device = lastConnectedDevice,
           !isStreamPausedForBackground {
            if updatingAudio {
                audioNeedsReconcile = true
                return
            }
            let generation = streamGeneration
            updatingAudio = true
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    if self.streamGeneration == generation {
                        self.updatingAudio = false
                    }
                }
                do {
                    try await self.configureAudio(for: device)
                } catch is CancellationError {
                    return
                } catch {
                    if self.streamGeneration == generation {
                        self.audioFailed(error)
                    }
                }
            }
        }
#endif
    }

    public func setPreferredInputUID(_ uid: String?, for target: KVMDevice?) {
        let normalized = ConnectionAudioPreferences.normalizedInputUID(uid)
        audioSettings.update(for: target, preferredInputUID: .some(normalized))
        let isCurrentOrUnbound = target == nil || target.map(isAudioTarget) == true
        guard isCurrentOrUnbound else { return }
#if os(macOS)
        let currentOutput = audioDefaults.string(forKey: audioOutputDeviceUIDDefaultsKey)
        applyAudioDeviceSelection(
            inputUID: normalized,
            outputUID: currentOutput,
            preferNonBluetoothMic: preferNonBluetoothMicWhenBluetoothOutputActive
        )
#elseif os(iOS) || os(visionOS)
        applyAudioDeviceSelection(
            inputUID: normalized,
            outputUID: nil,
            preferNonBluetoothMic: preferNonBluetoothMicWhenBluetoothOutputActive
        )
#endif
    }

    public func setPlaybackVolume(_ value: Double, for device: KVMDevice?) {
        guard value.isFinite else { return }
        audioSettings.update(for: device, volume: value)
        guard let device, isAudioTarget(device) else { return }
        let preferences = audioPreferences(for: device)
        for receiver in audioPeerConnection?.receivers ?? [] {
            (receiver.track as? RTCAudioTrack)?.source.volume = preferences.volume
        }
    }

    public func setAudio(microphone: Bool, enabled: Bool, for target: KVMDevice? = nil) async {
        let device = target ?? lastConnectedDevice
        let current = device.map(isAudioTarget) ?? false
        if microphone {
            audioSettings.update(for: device, microphone: enabled)
        } else {
            audioSettings.update(for: device, playback: enabled)
        }
        guard current, let device else { return }
        audioNotice = nil
        if microphone && !enabled {
            localAudioTrack?.isEnabled = false
            micEnabled = false
        } else if !microphone && !enabled {
            audioEnabled = false
            for receiver in audioPeerConnection?.receivers ?? [] {
                receiver.track?.isEnabled = false
            }
        }
        guard !updatingAudio else {
            audioNeedsReconcile = true
            return
        }
        guard janusSessionId != nil, janusHandleId != nil, !isConnecting else {
            audioNeedsReconcile = true
            return
        }
        let generation = streamGeneration
        updatingAudio = true
        defer { if generation == streamGeneration { updatingAudio = false } }
        do {
            try await configureAudio(for: device)
        } catch {
            if generation == streamGeneration { audioFailed(error) }
        }
    }

    func reconcilePendingAudioAfterConnectIfNeeded() {
        guard !isStreamPausedForBackground,
              !signalingLost,
              janusSessionId != nil,
              janusHandleId != nil,
              !isConnecting,
              let device = lastConnectedDevice else { return }
        let desired = preferredAudio
        guard audioNeedsReconcile
                || desired.playback != audioEnabled
                || desired.microphone != micEnabled else { return }
        guard !updatingAudio else {
            audioNeedsReconcile = true
            return
        }
        let generation = streamGeneration
        updatingAudio = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.streamGeneration == generation {
                    self.updatingAudio = false
                }
            }
            do {
                try await self.configureAudio(for: device)
            } catch is CancellationError {
                return
            } catch {
                if self.streamGeneration == generation {
                    self.audioFailed(error)
                }
            }
        }
    }

    func audioFailed(_ error: Error) {
        audioRecoveryTask?.cancel()
        audioRecoveryTask = nil
        audioRecoveryAttempt = 0
        clearAudioPeer(deactivateNativeSession: true)
        audioEnabled = false
        micEnabled = false
        var updated = audioTelemetry
        updated.audioIceState = "failed"
        updated.clearDynamicRTPStats()
        audioTelemetry = updated
        audioNotice = "Audio could not start. \(error.localizedDescription)"
    }

    func clearAudioPeer(deactivateNativeSession: Bool = true) {
#if os(iOS) || os(visionOS)
        let rtcSession = RTCAudioSession.sharedInstance()
        let shouldDeactivate = deactivateNativeSession && ownsNativeAudioSession
        if rtcSession.isAudioEnabled {
            rtcSession.isAudioEnabled = false
        }
        if shouldDeactivate {
            ownsNativeAudioSession = false
        }
#endif
        localAudioTrack?.isEnabled = false
        localAudioSender = nil
        localAudioTrack = nil
        audioPeerConnection?.close()
        audioPeerConnection = nil
#if os(iOS) || os(visionOS)
        if shouldDeactivate {
            // Release RTCAudioSession after WebRTC stops the audio unit and outside the session lock.
            setNativeAudioSessionActive(false)
        }
#endif
    }

#if os(iOS) || os(visionOS)
    private func isHeadphoneRouteWithoutAcousticLoop(session: AVAudioSession) -> Bool {
        let outputs = session.currentRoute.outputs
        guard !outputs.isEmpty else { return false }
        return outputs.allSatisfy { port in
            switch port.portType {
            case .headphones, .bluetoothA2DP, .bluetoothLE, .lineOut:
                return true
            default:
                return false
            }
        }
    }

    private func setNativeAudioSessionActive(_ active: Bool) {
        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.lockForConfiguration()
        defer { rtcSession.unlockForConfiguration() }
        do {
            try rtcSession.setActive(active)
        } catch {
            print("Failed to \(active ? "activate" : "deactivate") RTCAudioSession: \(error)")
        }
    }

    private func configureNativeAudioSession(isRestart: Bool) {
        let session = AVAudioSession.sharedInstance()
        let rtcSession = RTCAudioSession.sharedInstance()

        let headphoneNoLoop = isHeadphoneRouteWithoutAcousticLoop(session: session)
        let initialInputs = session.availableInputs ?? []
        let initialSavedInputPort = persistedPreferredInputUID.flatMap { uid in
            initialInputs.first { $0.uid == uid }
        }
        var wantsBluetoothHFP = WebRTCAudioRouting.shouldEnableBluetoothHFP(
            activePreferredInputPortType: initialSavedInputPort?.portType,
            availableInputPortTypes: initialInputs.map(\.portType)
        )

        let configuration = RTCAudioSessionConfiguration()
        configuration.sampleRate = 48_000
        configuration.ioBufferDuration = 0.005

        if micEnabled {
            configuration.category = AVAudioSession.Category.playAndRecord.rawValue
            configuration.mode = headphoneNoLoop
                ? AVAudioSession.Mode.default.rawValue
                : AVAudioSession.Mode.voiceChat.rawValue
#if os(iOS)
            var options: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP, .defaultToSpeaker]
            if wantsBluetoothHFP {
                options.insert(.allowBluetoothHFP)
            }
            configuration.categoryOptions = options
#else
            var options: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP]
            if wantsBluetoothHFP {
                options.insert(.allowBluetoothHFP)
            }
            configuration.categoryOptions = options
#endif
        } else {
            configuration.category = AVAudioSession.Category.playback.rawValue
            configuration.mode = AVAudioSession.Mode.default.rawValue
            configuration.categoryOptions = []
            let maxChannels = rtcSession.maximumOutputNumberOfChannels
            configuration.outputNumberOfChannels = maxChannels > 0 ? min(2, maxChannels) : 2
        }

        RTCAudioSessionConfiguration.setWebRTC(configuration)

#if os(visionOS)
        if let adm = factory?.audioDeviceModule {
            adm.duckingLevel = .min
            adm.isVoiceProcessingBypassed = headphoneNoLoop
        }
#endif

        rtcSession.lockForConfiguration()
        rtcSession.ignoresPreferredAttributeConfigurationErrors = true
        do {
            try rtcSession.setConfiguration(configuration)
        } catch {
            print("Failed to configure RTCAudioSession: \(error)")
        }

        if isRestart || !ownsNativeAudioSession {
            do {
                try rtcSession.setActive(true)
                ownsNativeAudioSession = true
            } catch {
                print("Failed to activate RTCAudioSession: \(error)")
            }
        }

        if micEnabled {
            if let targetUID = persistedPreferredInputUID {
                var postConfigInputs = session.availableInputs ?? []
                var savedInputPort = postConfigInputs.first { $0.uid == targetUID }

                if savedInputPort == nil && !wantsBluetoothHFP {
                    configuration.categoryOptions.insert(.allowBluetoothHFP)
                    RTCAudioSessionConfiguration.setWebRTC(configuration)
                    do {
                        try rtcSession.setConfiguration(configuration)
                    } catch {
                        print("Failed to probe RTCAudioSession Bluetooth HFP inputs: \(error)")
                    }
                    postConfigInputs = session.availableInputs ?? []
                    savedInputPort = postConfigInputs.first { $0.uid == targetUID }
                    let postOnlyHFP = WebRTCAudioRouting.shouldEnableBluetoothHFP(
                        activePreferredInputPortType: nil,
                        availableInputPortTypes: postConfigInputs.map(\.portType)
                    )
                    if savedInputPort?.portType == .bluetoothHFP || (savedInputPort == nil && postOnlyHFP) {
                        wantsBluetoothHFP = true
                    } else {
                        configuration.categoryOptions.remove(.allowBluetoothHFP)
                        RTCAudioSessionConfiguration.setWebRTC(configuration)
                        do {
                            try rtcSession.setConfiguration(configuration)
                        } catch {
                            print("Failed to revert RTCAudioSession Bluetooth HFP option: \(error)")
                        }
                    }
                } else if let savedInputPort, savedInputPort.portType == .bluetoothHFP, !wantsBluetoothHFP {
                    wantsBluetoothHFP = true
                    configuration.categoryOptions.insert(.allowBluetoothHFP)
                    RTCAudioSessionConfiguration.setWebRTC(configuration)
                    do {
                        try rtcSession.setConfiguration(configuration)
                    } catch {
                        print("Failed to update RTCAudioSession Bluetooth HFP configuration: \(error)")
                    }
                }

                if let savedInputPort {
                    do {
                        try rtcSession.setPreferredInput(savedInputPort)
                    } catch {
                        print("Failed to restore preferred input: \(error)")
                    }
                }
            } else {
                if session.preferredInput != nil {
                    do {
                        try session.setPreferredInput(nil)
                    } catch {
                        print("Failed to clear preferred input: \(error)")
                    }
                }
                if initialInputs.isEmpty && !wantsBluetoothHFP {
                    let postConfigInputs = session.availableInputs ?? []
                    let postFallbackOnlyHFP = WebRTCAudioRouting.shouldEnableBluetoothHFP(
                        activePreferredInputPortType: nil,
                        availableInputPortTypes: postConfigInputs.map(\.portType)
                    )
                    if postFallbackOnlyHFP {
                        wantsBluetoothHFP = true
                        configuration.categoryOptions.insert(.allowBluetoothHFP)
                        RTCAudioSessionConfiguration.setWebRTC(configuration)
                        do {
                            try rtcSession.setConfiguration(configuration)
                        } catch {
                            print("Failed to update RTCAudioSession Bluetooth HFP fallback: \(error)")
                        }
                    }
                }
            }
        }
        rtcSession.unlockForConfiguration()

        if ownsNativeAudioSession {
            rtcSession.isAudioEnabled = true
        }
        refreshAudioHardwareTelemetry()
    }

    private func enableNativeAudio() {
        configureNativeAudioSession(isRestart: false)
    }

    private func handleNativeAudioMediaServicesReset() {
        guard !isStreamPausedForBackground else { return }
        guard !isHandlingMediaServicesReset else { return }
        guard audioEnabled || micEnabled, let device = lastConnectedDevice else {
            ownsNativeAudioSession = false
            return
        }

        isHandlingMediaServicesReset = true
        defer { isHandlingMediaServicesReset = false }

        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.isAudioEnabled = false
        if ownsNativeAudioSession {
            ownsNativeAudioSession = false
            setNativeAudioSessionActive(false)
        }

#if os(visionOS)
        if let adm = factory?.audioDeviceModule {
            _ = adm.setEngineAvailability(RTCAudioEngineAvailability(isInputAvailable: false, isOutputAvailable: false))
            _ = adm.setEngineAvailability(RTCAudioEngineAvailability(isInputAvailable: true, isOutputAvailable: true))
        }
#endif

        configureNativeAudioSession(isRestart: true)

        guard janusSessionId != nil, peerConnection != nil, !updatingAudio else {
            audioNeedsReconcile = true
            return
        }
        let generation = streamGeneration
        updatingAudio = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.streamGeneration == generation {
                    self.updatingAudio = false
                }
            }
            do {
                try await self.configureAudio(for: device)
            } catch is CancellationError {
                return
            } catch {
                if self.streamGeneration == generation {
                    self.audioFailed(error)
                }
            }
        }
    }
#endif

    func configureAudio(for device: KVMDevice, cancelPendingRecovery: Bool = true) async throws {
        if cancelPendingRecovery {
            audioRecoveryTask?.cancel()
            audioRecoveryTask = nil
        }

        while true {
            guard let session = janusSessionId, let video = peerConnection else { return }
            let keepNativeSessionActive = preferredAudio.playback || preferredAudio.microphone
            let previousHandle = janusAudioHandleId
            janusAudioHandleId = nil
            clearAudioPeer(deactivateNativeSession: !keepNativeSessionActive)
            micEnabled = false
            audioEnabled = false
            if let previousHandle {
                await sendJanusDetach(sessionId: session, handleId: previousHandle)
            }
            guard !Task.isCancelled, peerConnection === video, janusSessionId == session, !isStreamPausedForBackground else {
                clearAudioPeer(deactivateNativeSession: true)
                throw CancellationError()
            }

            let desiredPlayback = preferredAudio.playback
            var desiredMicrophone = preferredAudio.microphone
            audioNeedsReconcile = false
            if desiredMicrophone {
                let granted = await requestMicrophoneAccess()
                guard !Task.isCancelled, peerConnection === video, janusSessionId == session, !isStreamPausedForBackground else {
                    clearAudioPeer(deactivateNativeSession: true)
                    throw CancellationError()
                }
                if !granted {
                    desiredMicrophone = false
                    audioSettings.update(for: device, microphone: false)
#if os(iOS) || os(visionOS)
                    audioNotice = "Allow Overlook in Settings → Privacy & Security → Microphone to share your microphone."
#else
                    audioNotice = "Allow Overlook in System Settings → Privacy & Security → Microphone to share your microphone."
#endif
                }
            }
            if audioNeedsReconcile || preferredAudio.playback != desiredPlayback || preferredAudio.microphone != desiredMicrophone {
                continue
            }
            audioEnabled = desiredPlayback
            micEnabled = desiredMicrophone
            guard audioEnabled || micEnabled else {
                clearAudioPeer(deactivateNativeSession: true)
                audioSetupStartTimeNs = nil
                var updated = audioTelemetry
                updated.audioIceState = "closed"
                updated.setupDurationMs = nil
                updated.clearDynamicRTPStats()
                audioTelemetry = updated
                return
            }

            audioSetupStartTimeNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
#if os(macOS)
            rebuildMacOSAudioFactoryIfNeeded(force: false, isMicRequested: micEnabled)
#endif
            guard let activeFactory = factory else { throw WebRTCError.factoryNotInitialized }

            let constraints = RTCMediaConstraints(
                mandatoryConstraints: nil,
                optionalConstraints: [
                    "OfferToReceiveAudio": desiredPlayback ? "true" : "false",
                    "OfferToReceiveVideo": "false",
                ]
            )
            guard let audio = activeFactory.peerConnection(with: video.configuration, constraints: constraints, delegate: self)
            else { throw WebRTCError.factoryNotInitialized }
            audioPeerConnection = audio
            if micEnabled {
                setupLocalMicrophoneTrackIfNeeded(factory: activeFactory, peerConnection: audio)
            }

            let response = try await requestJanus([
                "janus": "attach",
                "plugin": "janus.plugin.ustreamer",
                "transaction": makeJanusTransaction(),
                "session_id": session,
            ], isAudioAttach: true)
            guard let data = response["data"] as? [String: Any], let handle = data["id"] as? Int else {
                throw WebRTCError.signalingConnectionLost
            }
            janusAudioHandleId = handle

            do {
                guard !Task.isCancelled, peerConnection === video, audioPeerConnection === audio, !isStreamPausedForBackground else {
                    throw CancellationError()
                }
                if audioNeedsReconcile || preferredAudio.playback != desiredPlayback || preferredAudio.microphone != desiredMicrophone {
                    continue
                }
#if os(iOS) || os(visionOS)
                enableNativeAudio()
#else
                refreshAudioHardwareTelemetry()
#endif
                try await sendJanusMessage([
                    "janus": "message",
                    "transaction": makeJanusTransaction(),
                    "session_id": session,
                    "handle_id": handle,
                    "body": [
                        "request": "watch",
                        "params": [
                            "orientation": 0,
                            "audio": audioEnabled,
                            "video": false,
                            "mic": micEnabled,
                            "camera": false,
                        ],
                    ],
                ])
                guard !Task.isCancelled, peerConnection === video, audioPeerConnection === audio, !isStreamPausedForBackground else {
                    throw CancellationError()
                }
                if !audioNeedsReconcile && preferredAudio.playback == desiredPlayback && preferredAudio.microphone == desiredMicrophone {
                    var updated = audioTelemetry
                    updated.audioIceState = "checking"
                    audioTelemetry = updated
                    return
                }
            } catch {
                if janusAudioHandleId == handle {
                    janusAudioHandleId = nil
                    Task { @MainActor [weak self] in
                        await self?.sendJanusDetach(sessionId: session, handleId: handle)
                    }
                }
                clearAudioPeer(deactivateNativeSession: true)
                throw error
            }
        }
    }

    func handleAudioIceConnectionStateChange(_ state: RTCIceConnectionState) {
        let stateName: String
        switch state {
        case .new: stateName = "new"
        case .checking: stateName = "checking"
        case .connected: stateName = "connected"
        case .completed: stateName = "completed"
        case .failed: stateName = "failed"
        case .disconnected: stateName = "disconnected"
        case .closed: stateName = "closed"
        default: stateName = "unknown"
        }

        var updated = audioTelemetry
        updated.audioIceState = stateName
        if (state == .connected || state == .completed), let startNs = audioSetupStartTimeNs {
            updated.setupDurationMs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- startNs) / 1_000_000.0
            audioSetupStartTimeNs = nil
        }
        if updated != audioTelemetry {
            audioTelemetry = updated
        }

        if state == .connected || state == .completed {
            audioRecoveryTask?.cancel()
            audioRecoveryTask = nil
            audioRecoveryAttempt = 0
            refreshAudioHardwareTelemetry()
            return
        }

        guard state == .disconnected || state == .failed || state == .closed else { return }
        let videoState = peerConnection?.iceConnectionState
        guard videoState == .connected || videoState == .completed else { return }
        guard audioEnabled || micEnabled else { return }
        guard !isStreamPausedForBackground, !updatingAudio, !signalingLost else { return }
        scheduleAudioRecovery()
    }

    func scheduleAudioRecovery() {
        guard audioRecoveryTask == nil else { return }
        guard audioRecoveryAttempt < 4 else {
            clearAudioPeer(deactivateNativeSession: true)
            audioEnabled = false
            micEnabled = false
            audioRecoveryAttempt = 0
            var updated = audioTelemetry
            updated.audioIceState = "failed"
            updated.clearDynamicRTPStats()
            audioTelemetry = updated
            audioNotice = "Audio connection could not be recovered after retries."
            return
        }
        let attempt = audioRecoveryAttempt
        audioRecoveryAttempt += 1
        let delaySeconds = 1 << attempt // 1s, 2s, 4s, 8s
        let generation = streamGeneration

        audioRecoveryTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(delaySeconds))
            } catch {
                if let self, self.streamGeneration == generation {
                    self.audioRecoveryTask = nil
                }
                return
            }
            guard let self else { return }
            if self.streamGeneration == generation {
                self.audioRecoveryTask = nil
            }
            guard self.streamGeneration == generation,
                  !self.isStreamPausedForBackground,
                  !self.signalingLost,
                  let device = self.lastConnectedDevice,
                  let videoState = self.peerConnection?.iceConnectionState,
                  videoState == .connected || videoState == .completed,
                  (self.preferredAudio.playback || self.preferredAudio.microphone) else {
                return
            }
            guard !self.updatingAudio else {
                self.audioNeedsReconcile = true
                return
            }
            self.updatingAudio = true
            defer {
                if self.streamGeneration == generation {
                    self.updatingAudio = false
                }
            }
            do {
                try await self.configureAudio(for: device, cancelPendingRecovery: false)
            } catch is CancellationError {
                return
            } catch {
                if self.streamGeneration == generation {
                    if self.audioRecoveryAttempt < 4 {
                        self.scheduleAudioRecovery()
                    } else {
                        self.audioFailed(error)
                    }
                }
            }
        }
    }

    static func ensureMicrophoneAccess() async -> Bool {
#if os(iOS) || os(visionOS)
        return await AVAudioApplication.requestRecordPermission()
#elseif canImport(AVFoundation)
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        default:
            return false
        }
#else
        return false
#endif
    }

    static func microphoneAudioOptionalConstraints(
        for mode: MicrophoneNoiseCancellationMode,
        flags: AudioFeatureFlags = AudioFeatureFlags()
    ) -> [String: String] {
        let effectiveMode = AudioCapturePipelineFactory.effectiveNoiseCancellationMode(mode, flags: flags)
        return [
            "googNoiseSuppression": effectiveMode == .webrtcNS ? "true" : "false",
        ]
    }

    static func microphoneAudioConstraints(
        for mode: MicrophoneNoiseCancellationMode,
        flags: AudioFeatureFlags = AudioFeatureFlags()
    ) -> RTCMediaConstraints {
        RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: microphoneAudioOptionalConstraints(for: mode, flags: flags)
        )
    }

    private func setupLocalMicrophoneTrackIfNeeded(factory: RTCPeerConnectionFactory, peerConnection: RTCPeerConnection?) {
        guard localAudioTrack == nil else { return }
        guard let peerConnection else { return }

        let constraints = Self.microphoneAudioConstraints(for: preferredAudio.noiseCancellationMode, flags: featureFlags)
        let audioSource = factory.audioSource(with: constraints)
        let audioTrack = factory.audioTrack(with: audioSource, trackId: "audio0")
        localAudioTrack = audioTrack
        localAudioSender = peerConnection.add(audioTrack, streamIds: ["stream0"])
        configureLocalAudioSenderParameters()
    }

    func configureLocalAudioSenderParameters() {
        guard let sender = localAudioSender else { return }
        let params = sender.parameters
        guard !params.encodings.isEmpty else { return }
        for encoding in params.encodings {
            encoding.networkPriority = .high
            encoding.adaptiveAudioPacketTime = false
        }
        sender.parameters = params
    }
}

#if os(iOS) || os(visionOS)
extension WebRTCManager: RTCAudioSessionDelegate {
    nonisolated public func audioSessionDidBeginInterruption(_ session: RTCAudioSession) {
#if !os(visionOS)
        Task { @MainActor [weak self] in
            self?.localAudioTrack?.isEnabled = false
        }
#endif
    }

    nonisolated public func audioSessionDidEndInterruption(_ session: RTCAudioSession, shouldResumeSession: Bool) {
#if !os(visionOS)
        Task { @MainActor [weak self] in
            guard let self, !self.isStreamPausedForBackground, (self.audioEnabled || self.micEnabled) else { return }
            self.localAudioTrack?.isEnabled = self.micEnabled
            if shouldResumeSession, self.audioPeerConnection == nil, self.lastConnectedDevice != nil {
                self.scheduleAudioRecovery()
            } else if shouldResumeSession {
                self.configureNativeAudioSession(isRestart: true)
            }
        }
#endif
    }

    nonisolated public func audioSessionDidChangeRoute(
        _ session: RTCAudioSession,
        reason: AVAudioSession.RouteChangeReason,
        previousRoute: AVAudioSessionRouteDescription
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if self.ownsNativeAudioSession && (self.audioEnabled || self.micEnabled) {
                if self.micEnabled, let uid = self.persistedPreferredInputUID {
                    let avSession = AVAudioSession.sharedInstance()
                    if avSession.preferredInput?.uid != uid,
                       let port = (avSession.availableInputs ?? []).first(where: { $0.uid == uid }) {
                        try? WebRTCAudioRouting.setPreferredInput(port)
                    }
                }
#if os(visionOS)
                if let adm = self.factory?.audioDeviceModule {
                    adm.isVoiceProcessingBypassed = self.isHeadphoneRouteWithoutAcousticLoop(session: AVAudioSession.sharedInstance())
                }
#endif
            }
            self.refreshAudioHardwareTelemetry()
        }
    }

    nonisolated public func audioSessionMediaServerReset(_ session: RTCAudioSession) {
#if !os(visionOS)
        Task { @MainActor [weak self] in
            self?.handleNativeAudioMediaServicesReset()
        }
#endif
    }
}
#endif

#if os(visionOS)
extension WebRTCManager: RTCAudioDeviceModuleDelegate {
    nonisolated public func audioDeviceModule(
        _ audioDeviceModule: RTCAudioDeviceModule,
        didReceiveSpeechActivityEvent speechActivityEvent: RTCSpeechActivityEvent
    ) {}

    nonisolated public func audioDeviceModule(
        _ audioDeviceModule: RTCAudioDeviceModule,
        didCreateEngine engine: AVAudioEngine
    ) -> Int {
        0
    }

    nonisolated public func audioDeviceModule(
        _ audioDeviceModule: RTCAudioDeviceModule,
        willStartEngine engine: AVAudioEngine,
        isPlayoutEnabled: Bool,
        isRecordingEnabled: Bool
    ) -> Int {
        0
    }

    nonisolated public func audioDeviceModule(
        _ audioDeviceModule: RTCAudioDeviceModule,
        didStopEngine engine: AVAudioEngine,
        isPlayoutEnabled: Bool,
        isRecordingEnabled: Bool
    ) -> Int {
        0
    }

    nonisolated public func audioDeviceModule(
        _ audioDeviceModule: RTCAudioDeviceModule,
        didDisableEngine engine: AVAudioEngine,
        isPlayoutEnabled: Bool,
        isRecordingEnabled: Bool
    ) -> Int {
        0
    }

    nonisolated public func audioDeviceModule(
        _ audioDeviceModule: RTCAudioDeviceModule,
        willReleaseEngine engine: AVAudioEngine
    ) -> Int {
        0
    }

    nonisolated public func audioDeviceModule(
        _ audioDeviceModule: RTCAudioDeviceModule,
        engine: AVAudioEngine,
        configureInputFromSource source: AVAudioNode?,
        toDestination destination: AVAudioNode,
        format: AVAudioFormat,
        context: [AnyHashable: Any]
    ) -> Int {
        0
    }

    nonisolated public func audioDeviceModule(
        _ audioDeviceModule: RTCAudioDeviceModule,
        engine: AVAudioEngine,
        configureOutputFromSource source: AVAudioNode,
        toDestination destination: AVAudioNode?,
        format: AVAudioFormat,
        context: [AnyHashable: Any]
    ) -> Int {
        0
    }

    nonisolated public func audioDeviceModuleDidUpdateDevices(_ audioDeviceModule: RTCAudioDeviceModule) {
        Task { @MainActor [weak self] in
            self?.refreshAudioHardwareTelemetry()
        }
    }

    nonisolated public func audioDeviceModule(
        _ audioDeviceModule: RTCAudioDeviceModule,
        didBeginInterruptionWithReason reason: AVAudioSession.InterruptionReason
    ) {
        Task { @MainActor [weak self] in
            self?.localAudioTrack?.isEnabled = false
        }
    }

    nonisolated public func audioDeviceModule(
        _ audioDeviceModule: RTCAudioDeviceModule,
        didEndInterruptionWithShouldResume shouldResume: Bool
    ) {
        Task { @MainActor [weak self] in
            guard let self, !self.isStreamPausedForBackground, (self.audioEnabled || self.micEnabled) else { return }
            self.localAudioTrack?.isEnabled = self.micEnabled
            if shouldResume, self.audioPeerConnection == nil, self.lastConnectedDevice != nil {
                self.scheduleAudioRecovery()
            } else if shouldResume {
                self.configureNativeAudioSession(isRestart: true)
            }
        }
    }

    nonisolated public func audioDeviceModuleMediaServicesWereReset(_ audioDeviceModule: RTCAudioDeviceModule) {
        Task { @MainActor [weak self] in
            self?.handleNativeAudioMediaServicesReset()
        }
    }
}
#endif
#endif
