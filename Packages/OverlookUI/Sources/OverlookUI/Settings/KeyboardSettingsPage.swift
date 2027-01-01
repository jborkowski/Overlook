import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS)
import UIKit
#endif
import OverlookFoundation
import OverlookDevice
import OverlookInput

extension WebUISettingsPanel {
    @ViewBuilder var keyboardPage: some View {
        @Bindable var inputManager = inputManager
        Section {
            #if os(macOS)
            Toggle("Exclusive keyboard capture", isOn: $inputManager.usesExclusiveKeyboard)
            if inputManager.usesExclusiveKeyboard {
                Picker("Return to this Mac", selection: $inputManager.releaseKey) {
                    ForEach(KeyboardRelease.allCases) { key in Text(key.keyNames).tag(key) }
                }
                CaptureFrameColorControl()
            }
            #endif
            Picker("Local keyboard", selection: $inputManager.localKeyboardLayout) {
                ForEach(LocalKeyboardLayout.allCases) { layout in
                    Text(layout.displayName).tag(layout)
                }
            }
        } header: {
            #if os(visionOS)
            Text("Control from this Apple Vision Pro")
            #elseif os(iOS)
            Text("Control from this iPad")
            #elseif os(macOS)
            Text("Control from this Mac")
            #endif
        } footer: {
            #if os(visionOS)
            sectionFooter("visionOS reserves some keyboard shortcuts. Choose which commands to send in Shortcuts and match the local keyboard layout to your physical keyboard.")
            #elseif os(iOS)
            sectionFooter("iPadOS reserves some keyboard shortcuts. Choose which commands to send in Shortcuts and match the local keyboard layout to your physical keyboard.")
            #elseif os(macOS)
            sectionFooter(
                (inputManager.usesExclusiveKeyboard
                    ? "Click the video to send shortcuts to the remote computer. Press \(inputManager.releaseKey.keyNames) to return control to this Mac."
                    : "Standard control keeps macOS shortcuts on this Mac. Choose which commands to send in Shortcuts.")
                + " Choose your Mac’s physical keyboard layout so live typing maps accurately to the remote KVM keymap."
            )
            #endif
        }
        Section {
            if let device = liveSettingsDevice {
                LabeledContent("Connection", value: device.displayName)
                Picker("Paste layout", selection: Binding(
                    get: { device.pasteKeymap ?? "" },
                    set: { newValue in
                        let normalized = newValue.isEmpty ? nil : newValue
                        kvmDeviceManager.setPasteKeymap(normalized, for: device)
                        if kvmDeviceManager.connectedDevice?.matches(host: device.host, port: device.port) == true {
                            inputManager.setKeyboardDevice(liveSettingsDevice ?? device)
                        }
                    }
                )) {
                    Text(automaticPasteKeymapLabel()).tag("")
                    ForEach(availablePasteKeymaps(current: device.pasteKeymap), id: \.self) { keymap in
                        Text(KeyboardLayoutKind(identifier: keymap).displayName).tag(keymap)
                    }
                }
            } else {
                Text("Select a connection to customize its paste layout.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Paste layout")
        } footer: {
            sectionFooter("If pasted characters look wrong, match the paste layout to the remote computer’s keyboard. This choice is saved per device.")
        }
        remoteControls {
            Section("Remote keyboard") {
                Toggle("Keyboard control", isOn: configBinding(
                    get: { $0.keyboardControl }, set: { $0.keyboardControl = $1 }, defaultValue: true
                ))
                Picker("KVM keymap", selection: configBinding(
                    get: { $0.keymap }, set: { $0.keymap = $1 }, defaultValue: "en-us"
                )) {
                    ForEach(availableKeymaps(), id: \.self) { Text($0).tag($0) }
                }
            }
        }
    }

    @ViewBuilder var shortcutsPage: some View {
        Section {
            if let device = settingsDevice {
                LabeledContent("Connection", value: device.displayName)
                ForEach([RemoteKeyboardAction.paste, .copyScreenText]) { action in
                    RemoteKeyboardShortcutRow(action: action, isActive: isPresented, connection: device.connectionString,
                                              recordingAction: $recordingShortcut)
                }
                .id(device.connectionString.lowercased())
            } else {
                Text("Select a connection to customize its clipboard shortcuts.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Clipboard")
        } footer: {
            if settingsDevice != nil {
                sectionFooter("Use the remote computer’s usual keys to copy and paste there. These shortcuts transfer text between machines. Clear a shortcut to use its Clipboard menu action only.")
            }
        }
        #if os(macOS)
        if inputManager.usesExclusiveKeyboard {
            Section("During exclusive capture") {
                shortcut("Return to this Mac", inputManager.releaseKey.keyNames)
                Button("Keyboard Settings") { search = ""; page = .keyboard }
            }
        } else {
            standardShortcuts
        }
        #elseif os(iOS) || os(visionOS)
        standardShortcuts
        #endif
        if let shortcuts = config?.shortcuts, !shortcuts.isEmpty {
            Section("KVM shortcuts") {
                ForEach(shortcuts, id: \.self) { shortcut($0.label, $0.keys.joined(separator: " + ")) }
            }
        }
    }

    private var standardShortcuts: some View {
        Section("Standard control · All connections") {
            ForEach([RemoteKeyboardAction.insert, .ctrlAltDelete]) { action in
                RemoteKeyboardShortcutRow(action: action, isActive: isPresented, connection: settingsDevice?.connectionString,
                                          recordingAction: $recordingShortcut)
            }
        }
    }

    private func shortcut(_ title: String, _ keys: String) -> some View {
        LabeledContent(title) {
            Text(keys).font(.system(.body, design: .rounded).weight(.medium))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 5))
        }
    }

    @ViewBuilder var mousePage: some View {
        #if os(macOS)
        @Bindable var inputManager = inputManager
        Section {
            Toggle("Natural scrolling", isOn: $inputManager.usesNaturalScrolling)
            if inputManager.naturalScrollingOverride != nil {
                Button("Use System Setting") { inputManager.naturalScrollingOverride = nil }
            }
        } header: {
            Text("From This Mac")
        } footer: {
            sectionFooter("By default, Overlook follows macOS. Changing Natural scrolling here affects only input sent from this Mac, not the KVM’s scrolling settings.")
        }
        #elseif os(iOS) || os(visionOS)
        PadTouchModeSettingsSection()
        #endif
        remoteControls { deviceMouseSettings }
    }

    @ViewBuilder private var deviceMouseSettings: some View {
        Section {
            Toggle("Mouse control", isOn: configBinding(
                get: { $0.mouseControl }, set: { $0.mouseControl = $1 }, defaultValue: true
            ))
            Picker("Tracking mode", selection: configBinding(
                get: { $0.isAbsoluteMouse }, set: { $0.isAbsoluteMouse = $1 }, defaultValue: true
            )) {
                Text("Absolute").tag(true)
                Text("Relative").tag(false)
            }
            integerSetting("Sensitivity", \.relativeSense, 10, 1...60)
            integerSetting("Polling rate", \.mousePolling, 10, 1...60)
            Toggle("Jiggle mouse", isOn: configBinding(
                get: { $0.mouseJiggle }, set: { $0.mouseJiggle = $1 }, defaultValue: false
            ))
        } header: {
            Text("Pointer")
        } footer: {
            sectionFooter("Absolute matches the pointer to its position in the video. Relative sends movement and uses the sensitivity above.")
        }
        Section("Scrolling") {
            Picker("Reverse scrolling", selection: configBinding(
                get: { $0.reverseScrolling }, set: { $0.reverseScrolling = $1 }, defaultValue: "STANDARD"
            )) {
                ForEach(reverseScrollingOptions, id: \.0) { value, label in
                    Text(value == "STANDARD" ? "Off" : label).tag(value)
                }
            }
            integerSetting("Scroll rate", \.scrollRate, 5, 1...30)
        }
    }

    private func availableKeymaps() -> [String] {
        if let keymaps {
            let list = keymaps.keymaps.available
            if let current = config?.keymap, !current.isEmpty, !list.contains(current) {
                return [current] + list
            }
            return list
        }
        if let current = config?.keymap, !current.isEmpty {
            return [current]
        }
        return ["en-us"]
    }

    /// Common kvmd keymap names, used when the device does not report its own list.
    private static let fallbackPasteKeymaps: [String] = [
        "en-us", "en-gb", "de", "de-ch", "fr", "fr-be", "fr-ch", "es", "it",
        "nl", "pt", "pt-br", "da", "fi", "no", "sv", "pl", "ja",
    ]

    private func availablePasteKeymaps(current: String?) -> [String] {
        var list = keymaps?.keymaps.available ?? []
        if list.isEmpty {
            list = Self.fallbackPasteKeymaps
        }
        if !list.contains(where: { $0.caseInsensitiveCompare("colemak") == .orderedSame }) {
            if let enUSIndex = list.firstIndex(where: { $0.caseInsensitiveCompare("en-us") == .orderedSame }) {
                list.insert("colemak", at: enUSIndex + 1)
            } else {
                list.insert("colemak", at: 0)
            }
        }
        // Keep a saved layout selectable even if the device no longer lists it.
        if let current, !current.isEmpty, !list.contains(current) {
            list.insert(current, at: 0)
        }
        return list
    }

    private func automaticPasteKeymapLabel() -> String {
        if let current = config?.keymap, !current.isEmpty {
            return "Automatic (\(current))"
        }
        return "Automatic"
    }
}

struct RemoteKeyboardShortcutRow: View {
    @Environment(InputManager.self) var inputManager
    #if os(iOS) || os(visionOS)
    @Environment(\.scenePhase) private var scenePhase
    #endif

    let action: RemoteKeyboardAction
    /// Recording stops when the settings panel is hidden.
    let isActive: Bool
    let connection: String?
    @Binding var recordingAction: RemoteKeyboardAction?

    @State private var isRecording = false
    #if os(macOS)
    @State private var keyMonitor: Any?
    #endif
    @State private var message: String?

    private var shortcut: RemoteKeyboardShortcut? {
        inputManager.shortcuts(for: connection)[action]
    }

    private var shortcutLabel: String {
        shortcut?.displayString ?? (action.isClipboardAction ? "Menu only" : "Disabled")
    }

    private var isAvailable: Bool {
        inputManager.isRemoteKeyboardActionAvailable(action)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(action.title)
                Spacer()
                Button(isRecording ? "Press shortcut…" : shortcutLabel) {
                    if isRecording {
                        stopRecording()
                    } else {
                        startRecording()
                    }
                }
                #if os(iOS) || os(visionOS)
                .buttonStyle(.borderless)
                #endif
                .frame(minWidth: 110)
                #if os(macOS)
                .help("Click to record a new shortcut")
                #endif
                .accessibilityLabel("\(action.title) shortcut")
                .accessibilityValue(isRecording ? "Recording" : shortcutLabel)
                #if os(iOS) || os(visionOS)
                .accessibilityHint("Use a hardware keyboard to record a shortcut")
                #endif

                Button(action: {
                    stopRecording()
                    message = inputManager.setRemoteKeyboardShortcut(nil, for: action, connection: connection)
                }) {
                    Image(systemName: "xmark.circle")
                }
                .buttonStyle(.borderless)
                .disabled(shortcut == nil)
                .help(action.isClipboardAction ? "Clear shortcut and use the Clipboard menu" : "Disable")
                .accessibilityLabel("Disable \(action.title) shortcut")

                if let defaultShortcut = action.defaultShortcut {
                    Button(action: {
                        stopRecording()
                        message = inputManager.setRemoteKeyboardShortcut(defaultShortcut, for: action, connection: connection)
                    }) {
                        Image(systemName: "arrow.counterclockwise")
                    }
                    .buttonStyle(.borderless)
                    .disabled(shortcut == defaultShortcut)
                    .help("Reset to \(defaultShortcut.displayString)")
                    .accessibilityLabel("Reset \(action.title) shortcut to default")
                }
            }
            .disabled(!isAvailable || (recordingAction != nil && recordingAction != action))

            if !isAvailable {
                Text("Not available with the WebRTC input transport.")
                    .foregroundColor(.secondary)
                    .font(.caption)
            } else if let message {
                Text(message)
                    .foregroundColor(.red)
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        #if os(iOS) || os(visionOS)
        .background(alignment: .topLeading) {
            ShortcutKeyRecorder(isRecording: isRecording, onKey: handleRecording)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { stopRecording() }
        }
        #endif
        .onChange(of: isAvailable) { _, available in
            if !available {
                stopRecording()
            }
        }
        .onChange(of: isActive) { _, active in
            if !active {
                stopRecording()
            }
        }
        .onDisappear {
            stopRecording()
        }
    }

    private func startRecording() {
        #if os(iOS) || os(visionOS)
        guard isActive, isAvailable, !isRecording, recordingAction == nil else { return }
        #elseif os(macOS)
        guard keyMonitor == nil else { return }
        #endif
        message = nil
        isRecording = true
        recordingAction = action
        #if os(macOS)
        // Capture the key press before menus and controls see it, so that app shortcuts
        // such as ⌘Q can be recorded (and then rejected) instead of being performed.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated {
                handleRecording(event)
            }
            return nil
        }
        #endif
    }

    private func stopRecording() {
        #if os(macOS)
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        keyMonitor = nil
        #endif
        isRecording = false
        if recordingAction == action { recordingAction = nil }
    }

    #if os(iOS) || os(visionOS)
    private func handleRecording(_ key: UIKey) {
        guard isRecording else { return }
        switch key.keyCode {
        case .keyboardEscape:
            stopRecording()
            return
        case .keyboardLeftControl, .keyboardLeftShift, .keyboardLeftAlt, .keyboardLeftGUI,
             .keyboardRightControl, .keyboardRightShift, .keyboardRightAlt, .keyboardRightGUI,
             .keyboardCapsLock:
            return
        default:
            break
        }
        guard !key.modifierFlags.intersection([.command, .control, .alternate]).isEmpty else {
            message = "Use Command, Control or Option in the shortcut."
            return
        }
        guard let recorded = RemoteKeyboardShortcut(key: key) else {
            message = "This key cannot be used in a shortcut. Try another key."
            return
        }
        saveRecording(recorded)
    }
    #elseif os(macOS)
    private func handleRecording(_ event: NSEvent) {
        guard isRecording else { return }
        if event.keyCode == 53 {
            stopRecording()
            return
        }
        guard !RemoteKeyboardShortcut.isModifierKey(event.keyCode) else { return }

        let recorded = RemoteKeyboardShortcut(keyCode: event.keyCode, modifiers: event.modifierFlags)
        if recorded.modifiers.intersection([.command, .control, .option]).isEmpty {
            // Keep recording until a combination with Command, Control or Option is pressed.
            message = "Use Command, Control or Option in the shortcut."
            return
        }
        saveRecording(recorded)
    }
    #endif

    private func saveRecording(_ shortcut: RemoteKeyboardShortcut) {
        stopRecording()
        message = inputManager.setRemoteKeyboardShortcut(shortcut, for: action, connection: connection)
    }
}

#if os(iOS) || os(visionOS)
private struct PadTouchModeSettingsSection: View {
    @AppStorage(PadTouchMode.preferenceKey) private var padTouchModeRaw = PadTouchMode.defaultMode.rawValue

    var body: some View {
        Section {
            Picker("Touch Input", selection: Binding(
                get: { PadTouchMode.resolved(padTouchModeRaw) },
                set: { padTouchModeRaw = $0.rawValue }
            )) {
                ForEach(PadTouchMode.allCases) { mode in
                    Label(mode.title, systemImage: mode.symbol).tag(mode)
                }
            }
        } header: {
            #if os(visionOS)
            Text("From This Apple Vision Pro")
            #else
            Text("From This iPad")
            #endif
        } footer: {
            #if os(visionOS)
            Text("Direct Touch clicks where you look or tap. Trackpad moves the remote pointer relative to your drag with smooth acceleration.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            #else
            Text("Trackpad moves the remote pointer relative to your finger with smooth acceleration. Direct Touch jumps the pointer under your finger.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            #endif
        }
    }
}

private struct ShortcutKeyRecorder: UIViewRepresentable {
    let isRecording: Bool
    let onKey: (UIKey) -> Void

    func makeUIView(context: Context) -> KeyView { KeyView() }

    func updateUIView(_ uiView: KeyView, context: Context) {
        uiView.onKey = isRecording ? onKey : nil
        uiView.updateFirstResponder()
    }

    static func dismantleUIView(_ uiView: KeyView, coordinator: ()) {
        uiView.onKey = nil
        uiView.updateFirstResponder()
    }

    // A plain first responder receives hardware key presses without opening a software keyboard.
    final class KeyView: UIView {
        var onKey: ((UIKey) -> Void)?

        override var canBecomeFirstResponder: Bool { onKey != nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            updateFirstResponder()
        }

        func updateFirstResponder() {
            if onKey != nil, window != nil {
                if !isFirstResponder { becomeFirstResponder() }
            } else if isFirstResponder {
                resignFirstResponder()
            }
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            guard let onKey else {
                super.pressesBegan(presses, with: event)
                return
            }
            let unhandled = presses.filter { $0.key == nil }
            for key in presses.compactMap(\.key) { onKey(key) }
            if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
        }
    }
}
#endif
