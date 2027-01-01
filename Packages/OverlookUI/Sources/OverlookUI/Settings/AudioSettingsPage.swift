import SwiftUI
#if os(iOS) || os(visionOS)
import AVFoundation
#if os(iOS)
import AVKit
#endif
import UIKit
#endif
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
            if let notice = webRTCManager.audioNotice { Text(notice).foregroundStyle(.secondary) }
            ConnectionAudioToggle(title: "Share microphone", manager: webRTCManager, device: settingsDevice, microphone: true)
            #if os(iOS) || os(visionOS)
            SettingsMicrophonePicker { recordError("Failed to change microphone: \($0.localizedDescription)") }
            #elseif os(macOS)
            audioPicker("Microphone", $audioInputDeviceUID, audioInputDevices)
            #endif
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
                Text("Reconnect after choosing a different input or output device.")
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
        #endif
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
        audioInputDevices = CoreAudioDevices.listInputDevices()
        audioOutputDevices = CoreAudioDevices.listOutputDevices()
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
    let onError: (Error) -> Void

    @State private var inputs: [AVAudioSessionPortDescription] = []
    @State private var preferredInputID = ""

    var body: some View {
        Group {
            if inputs.isEmpty {
                Text("Microphone choices appear when a stream uses an audio input.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Picker("Microphone", selection: Binding(get: { preferredInputID }, set: selectInput)) {
                    Text("Automatic").tag("")
                    ForEach(inputs, id: \.uid) { Text($0.portName).tag($0.uid) }
                }
            }
        }
        .onAppear(perform: refreshInputs)
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
            .receive(on: RunLoop.main)) { _ in
            refreshInputs()
        }
    }

    private func refreshInputs() {
        let session = AVAudioSession.sharedInstance()
        let available = session.availableInputs ?? []
        let preferredID = session.preferredInput?.uid
        inputs = available
        preferredInputID = available.first { $0.uid == preferredID }?.uid ?? ""
    }

    private func selectInput(_ id: String) {
        let session = AVAudioSession.sharedInstance()
        let input = session.availableInputs?.first { $0.uid == id }
        guard id.isEmpty || input != nil else {
            refreshInputs()
            return
        }
        do {
            try WebRTCAudioRouting.setPreferredInput(input)
        } catch {
            onError(error)
        }
        refreshInputs()
    }
}
#endif
