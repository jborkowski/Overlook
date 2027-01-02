import SwiftUI
#if os(iOS) || os(visionOS)
import AVFoundation
#if os(iOS)
import AVKit
#endif
import UIKit
#endif
import OverlookDevice
import OverlookStreaming

extension WebUISettingsPanel {
    @ViewBuilder var audioPage: some View {
        Section {
            ConnectionAudioToggle(title: "Play remote audio", manager: webRTCManager, device: settingsDevice, microphone: false)
            PlaybackVolumeControl(manager: webRTCManager, device: settingsDevice)
            #if os(iOS)
            LabeledContent("Audio output") {
                SettingsAudioRoutePicker().frame(width: 44, height: 44)
            }
            #elseif os(macOS)
            audioPicker("Output", $audioOutputDeviceUID, audioOutputDevices)
            #endif
        } header: {
            #if os(visionOS)
            Text("Listen on this Apple Vision Pro")
            #elseif os(iOS)
            Text("Listen on this iPad")
            #elseif os(macOS)
            Text("Listen on this Mac")
            #endif
        }
        Section("Send to the remote computer") {
            if let notice = activeAudioNotice {
                Text(notice)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ConnectionAudioToggle(title: "Share microphone", manager: webRTCManager, device: settingsDevice, microphone: true)
            #if os(iOS) || os(visionOS)
            SettingsMicrophonePicker(
                device: settingsDevice,
                webRTCManager: webRTCManager
            ) {
                recordError("Failed to change microphone: \($0.localizedDescription)")
            }
            #elseif os(macOS)
            audioPicker("Microphone", $audioInputDeviceUID, audioInputDevices)
            #endif
            if webRTCManager.featureFlags.micNoiseCancellation {
                Picker("Noise cancellation", selection: Binding(
                    get: { webRTCManager.audioPreferences(for: settingsDevice).noiseCancellationMode },
                    set: { webRTCManager.setNoiseCancellationMode($0, for: settingsDevice) }
                )) {
                    ForEach(availableNoiseCancellationModes, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
            }
            DisclosureGroup("Experimental audio") {
                Toggle("Mic noise cancellation", isOn: Binding(
                    get: { webRTCManager.featureFlags.micNoiseCancellation },
                    set: { enabled in
                        var flags = webRTCManager.featureFlags
                        flags.micNoiseCancellation = enabled
                        webRTCManager.setFeatureFlags(flags)
                    }
                ))
                Toggle("Speech activity monitor (code-vad)", isOn: Binding(
                    get: { webRTCManager.featureFlags.codeVADActivityMonitor },
                    set: { enabled in
                        var flags = webRTCManager.featureFlags
                        flags.codeVADActivityMonitor = enabled
                        if !enabled {
                            flags.codeVADSilenceGate = false
                        }
                        webRTCManager.setFeatureFlags(flags)
                    }
                ))
                Toggle("Side-chain silence gate (code-vad)", isOn: Binding(
                    get: { webRTCManager.featureFlags.codeVADSilenceGate },
                    set: { enabled in
                        var flags = webRTCManager.featureFlags
                        flags.codeVADSilenceGate = enabled
                        if enabled {
                            flags.codeVADActivityMonitor = true
                        }
                        webRTCManager.setFeatureFlags(flags)
                    }
                ))
            }
        }
        if hasAudioTelemetrySummary {
            Section(audioHardwareSectionTitle) {
                let telemetry = webRTCManager.audioTelemetry
                if let route = telemetry.activeRouteSummary {
                    LabeledContent("Active route") {
                        Text(route)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
                if let sampleRateHz = telemetry.sampleRateHz {
                    LabeledContent("Sample rate", value: formattedSampleRate(sampleRateHz))
                }
                if let ioBufferMs = telemetry.ioBufferDurationMs {
                    LabeledContent("IO buffer", value: formattedMilliseconds(ioBufferMs))
                }
                if let hwLatency = formattedHardwareLatency(telemetry) {
                    LabeledContent("Hardware latency", value: hwLatency)
                }
                if let micProcMs = telemetry.micProcessingLatencyMs {
                    LabeledContent("Mic processing latency", value: formattedMilliseconds(micProcMs))
                }
                if let speechActivity = formattedSpeechActivity(telemetry) {
                    LabeledContent("Speech activity", value: speechActivity)
                }
                if telemetry.isBluetoothHFPActive {
                    LabeledContent("Bluetooth profile", value: "HFP (8/16 kHz mono)")
                }
            }
        }
        Section {
            if let settingsDevice {
                Text("Sound, volume and microphone sharing are remembered for \(settingsDevice.displayName).")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("These choices apply to the next KVM you select or connect to during this session.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            #if os(macOS)
            if connected {
                Text("Input and output device changes apply immediately.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Refresh Devices") { refreshAudioDevices() }
                Spacer()
                if connected { reconnectStreamButton }
            }
            #elseif os(iOS) || os(visionOS)
            if connected { reconnectStreamButton }
            #endif
        }
        #if os(macOS)
        .onAppear { refreshAudioDevices() }
        .onChange(of: audioInputDeviceUID) { _, _ in applyMacOSAudioSelection() }
        .onChange(of: audioOutputDeviceUID) { _, _ in applyMacOSAudioSelection() }
        #endif
    }

    private var availableNoiseCancellationModes: [MicrophoneNoiseCancellationMode] {
        #if os(iOS)
        [.off, .webrtcNS]
        #else
        MicrophoneNoiseCancellationMode.allCases
        #endif
    }

    private var activeAudioNotice: String? {
        if let notice = webRTCManager.audioNotice {
            return notice
        }
        if webRTCManager.audioTelemetry.isBluetoothHFPActive {
            return "Bluetooth HFP microphone active (8/16 kHz mono). Select a wired or built-in mic for 48 kHz stereo audio."
        }
        return nil
    }

    private var audioHardwareSectionTitle: String {
        #if os(macOS)
        "Active audio hardware"
        #else
        "Active audio route"
        #endif
    }

    private var hasAudioTelemetrySummary: Bool {
        let telemetry = webRTCManager.audioTelemetry
        return telemetry.activeRouteSummary != nil
            || telemetry.sampleRateHz != nil
            || telemetry.ioBufferDurationMs != nil
            || telemetry.hardwareInputLatencyMs != nil
            || telemetry.hardwareOutputLatencyMs != nil
            || telemetry.micProcessingLatencyMs != nil
            || telemetry.speechProbability != nil
            || telemetry.isSpeechDetected != nil
            || telemetry.isBluetoothHFPActive
    }

    private func formattedSampleRate(_ hz: Double) -> String {
        let khz = hz / 1000.0
        if abs(khz.rounded() - khz) < 0.05 {
            return "\(Int(khz.rounded())) kHz"
        }
        return String(format: "%.1f kHz", khz)
    }

    private func formattedMilliseconds(_ ms: Double) -> String {
        String(format: "%.1f ms", ms)
    }

    private func formattedSpeechActivity(_ telemetry: AudioPipelineTelemetry) -> String? {
        switch (telemetry.isSpeechDetected, telemetry.speechProbability) {
        case let (isSpeech?, probability?):
            let pct = Int((min(1.0, max(0.0, probability)) * 100.0).rounded())
            return "\(isSpeech ? "Speech" : "Quiet") (\(pct)%)"
        case let (isSpeech?, nil):
            return isSpeech ? "Speech" : "Quiet"
        case let (nil, probability?):
            let pct = Int((min(1.0, max(0.0, probability)) * 100.0).rounded())
            return "\(pct)%"
        case (nil, nil):
            return nil
        }
    }

    private func formattedHardwareLatency(_ telemetry: AudioPipelineTelemetry) -> String? {
        switch (telemetry.hardwareInputLatencyMs, telemetry.hardwareOutputLatencyMs) {
        case let (inMs?, outMs?):
            return "In \(formattedMilliseconds(inMs)) · Out \(formattedMilliseconds(outMs))"
        case let (inMs?, nil):
            return "In \(formattedMilliseconds(inMs))"
        case let (nil, outMs?):
            return "Out \(formattedMilliseconds(outMs))"
        case (nil, nil):
            return nil
        }
    }

    private var reconnectStreamButton: some View {
        Button("Reconnect Stream", action: onReconnect)
            .disabled(webRTCManager.isConnecting)
    }

    #if os(macOS)
    private func audioPicker(_ title: String, _ selection: Binding<String>, _ devices: [CoreAudioDeviceInfo]) -> some View {
        Picker(title, selection: selection) {
            Text("System Default").tag("")
            if !selection.wrappedValue.isEmpty && !devices.contains(where: { $0.uid == selection.wrappedValue }) {
                Text("Unavailable").tag(selection.wrappedValue)
            }
            ForEach(devices, id: \.uid) { Text($0.name).tag($0.uid) }
        }
    }

    @MainActor
    private func refreshAudioDevices() {
        let devices = CoreAudioDevices.listDevices()
        audioInputDevices = devices.filter(\.hasInput)
        audioOutputDevices = devices.filter(\.hasOutput)
    }

    @MainActor
    private func applyMacOSAudioSelection() {
        webRTCManager.applyAudioDeviceSelection(
            inputUID: audioInputDeviceUID,
            outputUID: audioOutputDeviceUID,
            preferNonBluetoothMic: webRTCManager.preferNonBluetoothMicWhenBluetoothOutputActive
        )
    }
    #endif
}

#if os(iOS)
struct SettingsAudioRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
#endif

#if os(iOS) || os(visionOS)
struct SettingsMicrophonePicker: View {
    let device: KVMDevice?
    var webRTCManager: WebRTCManager
    let onError: (Error) -> Void

    @State private var inputs: [AVAudioSessionPortDescription] = []
    @State private var preferredInputID = ""
    @State private var savedDisplayID: String?

    private var savedPreferredInputUID: String? {
        ConnectionAudioPreferences.normalizedInputUID(
            webRTCManager.audioPreferences(for: device).preferredInputUID
        )
    }

    var body: some View {
        Group {
            if inputs.isEmpty {
                Text("Microphone choices appear when a stream uses an audio input.")
                    .font(.footnote).foregroundStyle(.secondary)
                if let savedID = savedDisplayID {
                    LabeledContent("Saved microphone") {
                        HStack(spacing: 8) {
                            Text(savedID)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button("Clear") { clearSavedInput() }
                                .buttonStyle(.borderless)
                        }
                    }
                }
            } else {
                Picker("Microphone", selection: Binding(get: { preferredInputID }, set: selectInput)) {
                    Text("Automatic").tag("")
                    if let savedID = savedDisplayID,
                       !inputs.contains(where: { $0.uid == savedID }) {
                        Text("Saved (\(savedID)) (Unavailable)").tag(savedID)
                    }
                    ForEach(inputs, id: \.uid) { Text($0.portName).tag($0.uid) }
                }
            }
        }
        .onAppear(perform: refreshInputs)
        .onChange(of: device?.id) { _, _ in refreshInputs() }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: RunLoop.main)) { _ in
            refreshInputs()
        }
    }

    private func refreshInputs() {
        let session = AVAudioSession.sharedInstance()
        let available = session.availableInputs ?? []
        let activePreferredID = session.preferredInput?.uid
        let savedID = savedPreferredInputUID
        inputs = available
        savedDisplayID = savedID
        if let activePreferredID, available.contains(where: { $0.uid == activePreferredID }) {
            preferredInputID = activePreferredID
        } else if let savedID, available.contains(where: { $0.uid == savedID }) {
            preferredInputID = savedID
        } else if let savedID, !available.isEmpty {
            preferredInputID = savedID
        } else {
            preferredInputID = ""
        }
    }

    private func persistPreferredInput(_ uid: String?) {
        webRTCManager.setPreferredInputUID(uid, for: device)
    }

    private func clearSavedInput() {
        persistPreferredInput(nil)
        refreshInputs()
    }

    private func selectInput(_ id: String) {
        let session = AVAudioSession.sharedInstance()
        let available = session.availableInputs ?? []
        let input = available.first { $0.uid == id }
        guard id.isEmpty || input != nil else {
            refreshInputs()
            return
        }
        do {
            try WebRTCAudioRouting.setPreferredInput(input)
            persistPreferredInput(id.isEmpty ? nil : id)
        } catch {
            onError(error)
        }
        refreshInputs()
    }
}
#endif
