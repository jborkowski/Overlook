import Foundation
#if os(macOS)
import CoreAudio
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

#if canImport(WebRTC) || canImport(LiveKitWebRTC)
extension WebRTCManager {
#if os(macOS)
    func startAudioDeviceChangeMonitoring() {
        guard audioDevicesListenerBlock == nil else { return }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            Task { @MainActor in
                self.handleAudioDevicesChanged()
            }
        }

        audioDevicesListenerBlock = block
        _ = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            audioDevicesListenerQueue,
            block
        )
    }

    func stopAudioDeviceChangeMonitoring() {
        guard let block = audioDevicesListenerBlock else { return }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        _ = AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            audioDevicesListenerQueue,
            block
        )

        audioDevicesListenerBlock = nil
        audioDeviceChangeDebounceTask?.cancel()
        audioDeviceChangeDebounceTask = nil
    }

    private func shouldAutoReconnectForMissingSelectedDevices() -> Bool {
        guard peerConnection != nil else { return false }

        let inputUID = audioDefaults.string(forKey: audioInputDeviceUIDDefaultsKey) ?? ""
        let outputUID = audioDefaults.string(forKey: audioOutputDeviceUIDDefaultsKey) ?? ""

        let selectedInputMissing = !inputUID.isEmpty && CoreAudioDevices.deviceID(forUID: inputUID) == nil
        let selectedOutputMissing = !outputUID.isEmpty && CoreAudioDevices.deviceID(forUID: outputUID) == nil

        let inputRelevant = micEnabled
        let outputRelevant = audioEnabled

        if selectedInputMissing && inputRelevant { return true }
        if selectedOutputMissing && outputRelevant { return true }
        return false
    }

    private func handleAudioDevicesChanged() {
        guard shouldAutoReconnectForMissingSelectedDevices() else { return }
        guard peerConnection != nil else { return }
        guard lastConnectedDevice != nil else { return }

        audioDeviceChangeDebounceTask?.cancel()
        audioDeviceChangeDebounceTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 800_000_000) } catch { return }
            self?.autoReconnectIfStillNeeded()
        }
    }

    private func autoReconnectIfStillNeeded() {
        guard isAutoReconnectInProgress == false else { return }
        guard let device = lastConnectedDevice else { return }
        guard shouldAutoReconnectForMissingSelectedDevices() else { return }

        let now = Date()
        if let last = lastAutoReconnectAt, now.timeIntervalSince(last) < 3.0 {
            return
        }
        lastAutoReconnectAt = now

        isAutoReconnectInProgress = true
        let generation = streamGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isAutoReconnectInProgress = false }
            guard self.streamGeneration == generation else { return }
            await self.reconnect(to: device)
        }
    }
#endif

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
        guard janusSessionId != nil, janusHandleId != nil, !isConnecting else { return }
        let generation = streamGeneration
        updatingAudio = true
        defer { if generation == streamGeneration { updatingAudio = false } }
        do {
            try await configureAudio(for: device)
        } catch {
            if generation == streamGeneration { audioFailed(error) }
        }
    }

    func audioFailed(_ error: Error) {
        clearAudioPeer()
        audioEnabled = false
        micEnabled = false
        audioNotice = "Audio could not start. \(error.localizedDescription)"
    }

    func clearAudioPeer() {
#if os(iOS) || os(visionOS)
        let shouldDeactivateAudio = ownsNativeAudioSession
        if shouldDeactivateAudio {
            ownsNativeAudioSession = false
            RTCAudioSession.sharedInstance().isAudioEnabled = false
        }
#endif
        localAudioTrack?.isEnabled = false
        localAudioSender = nil
        localAudioTrack = nil
        audioPeerConnection?.close()
        audioPeerConnection = nil
#if os(iOS) || os(visionOS)
        if shouldDeactivateAudio {
            // Release RTCAudioSession after WebRTC stops the audio unit and outside the session lock.
            setNativeAudioSessionActive(false)
        }
#endif
    }

#if os(iOS) || os(visionOS)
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

    private func enableNativeAudio() {
        // WebRTC owns interruptions and route changes; keep activation explicit so DSP sleeps when audio is off.
        let configuration = RTCAudioSessionConfiguration()
        if micEnabled {
            configuration.category = AVAudioSession.Category.playAndRecord.rawValue
#if os(iOS)
            configuration.categoryOptions = [.allowBluetoothHFP, .allowBluetoothA2DP, .defaultToSpeaker]
#else
            configuration.categoryOptions = [.allowBluetoothHFP, .allowBluetoothA2DP]
#endif
        } else {
            configuration.category = AVAudioSession.Category.playback.rawValue
            configuration.mode = AVAudioSession.Mode.default.rawValue
            configuration.categoryOptions = []
        }
        RTCAudioSessionConfiguration.setWebRTC(configuration)

        let rtcSession = RTCAudioSession.sharedInstance()
        rtcSession.lockForConfiguration()
        var activated = false
        do {
            try rtcSession.setConfiguration(configuration)
        } catch {
            print("Failed to configure RTCAudioSession: \(error)")
        }
        do {
            try rtcSession.setActive(true)
            activated = true
        } catch {
            print("Failed to activate RTCAudioSession: \(error)")
        }
        rtcSession.unlockForConfiguration()

        if activated {
            ownsNativeAudioSession = true
            rtcSession.isAudioEnabled = true
        }
    }
#endif

    func configureAudio(for device: KVMDevice) async throws {
        while true {
            guard let session = janusSessionId, let video = peerConnection, let factory else { return }
            let previousHandle = janusAudioHandleId
            janusAudioHandleId = nil
            clearAudioPeer()
            micEnabled = false
            audioEnabled = false
            if let previousHandle {
                try await sendJanusMessage(["janus": "detach", "transaction": makeJanusTransaction(),
                                            "session_id": session, "handle_id": previousHandle])
            }
            guard peerConnection === video, janusSessionId == session, !isStreamPausedForBackground else { throw CancellationError() }
            let desiredPlayback = preferredAudio.playback
            var desiredMicrophone = preferredAudio.microphone
            audioNeedsReconcile = false
            if desiredMicrophone {
                let granted = await requestMicrophoneAccess()
                guard peerConnection === video, janusSessionId == session, !isStreamPausedForBackground else { throw CancellationError() }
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
            guard audioEnabled || micEnabled else { return }

            let constraints = RTCMediaConstraints(mandatoryConstraints: nil,
                    optionalConstraints: ["OfferToReceiveAudio": "true", "OfferToReceiveVideo": "false"])
            guard let audio = factory.peerConnection(with: video.configuration, constraints: constraints, delegate: self)
            else { throw WebRTCError.factoryNotInitialized }
            audioPeerConnection = audio
            if micEnabled { setupLocalMicrophoneTrackIfNeeded(factory: factory, peerConnection: audio) }

            let response = try await requestJanus(["janus": "attach", "plugin": "janus.plugin.ustreamer",
                "transaction": makeJanusTransaction(), "session_id": session])
            guard peerConnection === video, audioPeerConnection === audio else { throw CancellationError() }
            guard let data = response["data"] as? [String: Any], let handle = data["id"] as? Int else {
                throw WebRTCError.signalingConnectionLost
            }
            janusAudioHandleId = handle
            guard !isStreamPausedForBackground else { throw CancellationError() }
            if audioNeedsReconcile || preferredAudio.playback != desiredPlayback || preferredAudio.microphone != desiredMicrophone {
                continue
            }
#if os(iOS) || os(visionOS)
            enableNativeAudio()
#endif
            try await sendJanusMessage([
                "janus": "message", "transaction": makeJanusTransaction(), "session_id": session, "handle_id": handle,
                "body": ["request": "watch", "params": ["orientation": 0, "audio": audioEnabled, "video": false,
                                                          "mic": micEnabled, "camera": false]]
            ])
            guard peerConnection === video, audioPeerConnection === audio else { throw CancellationError() }
            if !audioNeedsReconcile && preferredAudio.playback == desiredPlayback && preferredAudio.microphone == desiredMicrophone {
                return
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

    private func setupLocalMicrophoneTrackIfNeeded(factory: RTCPeerConnectionFactory, peerConnection: RTCPeerConnection?) {
        guard localAudioTrack == nil else { return }
        guard let peerConnection else { return }

        let audioSource = factory.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        let audioTrack = factory.audioTrack(with: audioSource, trackId: "audio0")
        localAudioTrack = audioTrack
        localAudioSender = peerConnection.add(audioTrack, streamIds: ["stream0"])
    }
}
#endif
