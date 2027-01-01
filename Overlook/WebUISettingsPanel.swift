import SwiftUI
#if os(iOS)
import AVFoundation
import AVKit
import UIKit
#if canImport(WebRTC)
@preconcurrency import WebRTC
#endif
#elseif os(macOS)
import AppKit
#endif

enum SettingsPage: String, CaseIterable, Identifiable {
    case connections = "Connections"
    case keyboard = "Keyboard"
    case shortcuts = "Shortcuts"
    case mouse = "Mouse"
    case video = "Video"
    case audio = "Audio"
    case appearance = "Appearance"
    case hardware = "KVM Hardware"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .connections: "display.2"
        case .keyboard: "keyboard"
        case .shortcuts: "command"
        case .mouse: "computermouse.fill"
        case .video: "video.fill"
        case .audio: "speaker.wave.2.fill"
        case .appearance: "circle.lefthalf.filled"
        case .hardware: "cpu"
        }
    }

    var color: Color {
        switch self {
        case .connections: .teal
        case .keyboard: .blue
        case .shortcuts: .indigo
        case .mouse: .orange
        case .video: .green
        case .audio: .pink
        case .appearance: .purple
        case .hardware: .gray
        }
    }

    private var keywords: String {
        switch self {
        case .connections: "device devices network saved add scan rename name address host port password forget startup automatically launch connect disconnect"
        case .keyboard: "capture exclusive control release escape accessibility paste layout keymap input frame border outline color colour opacity transparency"
        case .shortcuts: "copy clipboard paste record hotkey command insert delete keyboard actions"
        case .mouse: "control pointer mode absolute relative polling sensitivity scroll rate direction jiggle"
        case .video: "screen display quality latency fps bitrate frame rate gop resolution orientation cursor edid hdmi streamer delay power low power thermal"
        case .audio: "sound speaker microphone mic input output playback reconnect"
        case .appearance: "theme light dark system color mode"
        case .hardware: "device info platform model temperature fan hid led outputs jiggler video mode streamer msd virtual storage atx power gpio fingerbot strength reset restart troubleshooting maintenance errors history"
        }
    }

    static func matching(_ query: String) -> [Self] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return allCases.filter { page in
            let index = page.rawValue + " " + page.keywords
            return terms.allSatisfy { index.localizedCaseInsensitiveContains($0) }
        }
    }
}

struct WebUISettingsPanel: View {
    @Environment(WebRTCManager.self) var webRTCManager
    @Environment(InputManager.self) var inputManager
    @Environment(KVMDeviceManager.self) var kvmDeviceManager
    @Environment(PowerProfile.self) var powerProfile

    @Binding var isPresented: Bool
    @Binding var page: SettingsPage
    let settingsDevice: KVMDevice?
    @Binding var selectedDevice: KVMDevice?
    let isConnected: Bool
    let isConnecting: Bool
    let isRenderingPaused: Bool
    let onConnect: (KVMDevice) -> Void
    let onDisconnect: () -> Void
    let onReconnect: () -> Void
    let onForgetDevice: (KVMDevice) -> Void

    @State private var recordingShortcut: RemoteKeyboardAction?
    @State private var editingRemoteLoginPasswordDevice: KVMDevice?
    @State private var showingAddDevice = false
    @State private var savedDeviceAddress: String?

    @AppStorage("overlook.appAppearance") private var appAppearance: String = "system"

    #if os(macOS)
    @AppStorage("overlook.audio.inputDeviceUID") private var audioInputDeviceUID: String = ""
    @AppStorage("overlook.audio.outputDeviceUID") private var audioOutputDeviceUID: String = ""
    #endif

    @State private var config: GLKVMSystemConfig?
    /// The settings as the device last reported them. A save sends only what differs from these.
    @State private var deviceConfig: GLKVMSystemConfig?
    @State private var keymaps: GLKVMHidKeymapsState?
    @State private var streamerState: GLKVMStreamerState?
    @State private var deviceInfo: GLKVMDeviceInfo?
    @State private var hidState: GLKVMHidState?
    @State private var msdSummary: GLKVMMSDHardwareSummary?
    @State private var gpioState: GLKVMGpioState?
    @State private var atxState: ATXState?
    @State private var storedSystemConfig: GLKVMJSONObject?
    @State private var isLoading = false
    @State private var isApplying = false
    @State private var isApplyingStreamer = false
    @State private var isUpdatingHardware = false
    @State private var errorMessage: String?

    private struct ErrorEntry: Identifiable, Hashable {
        let id = UUID()
        let date: Date
        let message: String
    }

    private enum HardwareResetTarget: String, Identifiable {
        case hid
        case streamer
        case msd
        case inputAndVideo

        var id: String { rawValue }

        var title: String {
            switch self {
            case .hid: "Reset USB HID?"
            case .streamer: "Reset video streamer?"
            case .msd: "Reset virtual storage?"
            case .inputAndVideo: "Reset input and video?"
            }
        }

        var confirmLabel: String {
            switch self {
            case .hid: "Reset HID"
            case .streamer: "Reset Video Streamer"
            case .msd: "Reset Virtual Storage"
            case .inputAndVideo: "Reset"
            }
        }

        var message: String {
            switch self {
            case .hid: "The KVM will restart its virtual keyboard and mouse. Input may briefly stop."
            case .streamer: "The KVM will restart its video capture streamer. The picture may briefly stop."
            case .msd: "The KVM will reset its virtual storage (MSD) subsystem. Any mounted image may disconnect."
            case .inputAndVideo: "The KVM will restart its input and video services. Control and picture may briefly stop. The remote computer will stay on."
            }
        }
    }

    @State private var errorHistory: [ErrorEntry] = []
    @State private var showingErrorHistory: Bool = false

    @State private var search = ""
    #if os(iOS)
    @State private var compactColumn: NavigationSplitViewColumn = .detail
    #endif
    @State private var profileEditor: DisplayProfileEditor?
    @State private var pendingReset: HardwareResetTarget?
    @State private var isResetting = false
    @State private var customResolution = false
    @State private var initialResolution = ""
    @State private var hidJigglerInterval: Int = 60

    @State private var currentEdid: String = ""

    @State private var selectedVideoQualityPreset: Int = 1

    @State private var applyTask: Task<Void, Never>?
    @State private var applyStreamerTask: Task<Void, Never>?
    @State private var loadedClientID: ObjectIdentifier?
    @State private var hasPendingStreamerApply = false

    @State private var streamerDesiredFps: Int = 30
    @State private var streamerQuality: Int = 80
    @State private var streamerH264Bitrate: Int = 2000
    @State private var streamerH264Gop: Int = 30
    @State private var streamerZeroDelay: Bool = false
    @State private var streamerResolution: String = ""

    #if os(macOS)
    @State private var audioInputDevices: [CoreAudioDeviceInfo] = []
    @State private var audioOutputDevices: [CoreAudioDeviceInfo] = []
    #endif

    @State private var streamerDesiredFpsText: String = ""
    @State private var streamerQualityText: String = ""
    @State private var streamerH264BitrateText: String = ""
    @State private var streamerH264GopText: String = ""

    private var streamerFeatures: GLKVMStreamerState.Features? { streamerState?.features }
    private var streamerLimits: GLKVMStreamerState.Limits? { streamerState?.limits }

    private enum StreamerField: Hashable {
        case fps
        case quality
        case bitrate
        case gop
        case resolution
    }

    @FocusState private var focusedStreamerField: StreamerField?

    private let processingOptions: [(String, String)] = [
        ("low_latency_first", "Low latency"),
        ("quality_first", "Smart"),
    ]

    private let videoQualityCustomTag: Int = -1
    private let videoQualityInsaneTag: Int = 4

    private let appAppearanceOptions: [(String, String)] = [
        ("system", "System"),
        ("light", "Light"),
        ("dark", "Dark"),
    ]

    private let integerFormatter: NumberFormatter = {
        let nf = NumberFormatter()
        nf.numberStyle = .none
        nf.generatesDecimalNumbers = false
        return nf
    }()

    private let reverseScrollingOptions: [(String, String)] = [
        ("STANDARD", "Standard"),
        ("VERTICAL", "Vertical"),
        ("HORIZONTAL", "Horizontal"),
        ("BOTH", "Both"),
    ]

    private let themeOptions: [(String, String)] = [
        ("0", "Light"),
        ("1", "Dark"),
    ]

    private let videoModeOptions: [(String, String)] = [
        ("webrtc", "WebRTC"),
        ("direct", "Direct"),
        ("mjpeg", "MJPEG"),
    ]

    private static let excludedDiagnosticConfigKeys: Set<String> = [
        "language",
        "swap_cmd_ctrl",
        "port_names",
        "got_muted_panel_tip",
        "shortcuts",
        "orientation",
        "stream_quality",
        "video_mode",
        "show_cursor",
        "mouse_polling",
        "mouse_control",
        "relative_sense",
        "scroll_rate",
        "reverse_scrolling",
        "keyboard_control",
        "theme_mode",
        "mouse_jiggle",
        "keymap",
        "is_absolute_mouse",
        "fingerbot_strength",
        "video_processing",
    ]

    private var matchingPages: [SettingsPage] { SettingsPage.matching(search) }
    private var currentPage: SettingsPage? {
        matchingPages.contains(page) ? page : matchingPages.first
    }
    private var connected: Bool {
        kvmDeviceManager.connectedDevice != nil && kvmDeviceManager.glkvmClient != nil
    }
    private var busy: Bool { isLoading || isApplying || isApplyingStreamer || isUpdatingHardware || isResetting }
    private var liveSettingsDevice: KVMDevice? {
        guard let settingsDevice else { return nil }
        if let connected = kvmDeviceManager.connectedDevice,
           connected.matches(host: settingsDevice.host, port: settingsDevice.port) {
            return connected
        }
        return kvmDeviceManager.availableDevices.first {
            $0.matches(host: settingsDevice.host, port: settingsDevice.port)
        } ?? settingsDevice
    }

    var body: some View {
        settingsLayout
        .sheet(item: $profileEditor) { editor in
            DisplayProfileChooser(editor: editor)
        }
        .sheet(isPresented: $showingErrorHistory) {
            ErrorHistorySheet(entries: errorHistory)
        }
        .sheet(item: $editingRemoteLoginPasswordDevice) { device in
            RemoteLoginPasswordSheet(
                device: device,
                hasExistingPassword: kvmDeviceManager.hasSavedRemoteLoginPassword(for: device),
                initialPressReturn: kvmDeviceManager.remoteLoginPressReturn(for: device),
                onSave: { password, pressReturn in
                    kvmDeviceManager.setRemoteLoginPressReturn(pressReturn, for: device)
                    Task {
                        _ = await kvmDeviceManager.saveRemoteLoginPassword(password, for: device)
                    }
                },
                onClear: {
                    kvmDeviceManager.forgetRemoteLoginPassword(for: device)
                }
            )
        }
        .sheet(isPresented: $showingAddDevice) {
            AddDeviceSheet { address, name in
                let device = kvmDeviceManager.saveManualDevice(host: address.host, port: address.port, customName: name)
                selectedDevice = device
                savedDeviceAddress = device.connectionString
            }
        }
        .alert(
            pendingReset?.title ?? "",
            isPresented: Binding(
                get: { pendingReset != nil },
                set: { if !$0 { pendingReset = nil } }
            ),
            presenting: pendingReset
        ) { target in
            Button("Cancel", role: .cancel) {}
            Button(target.confirmLabel, role: .destructive) {
                Task { await performReset(target) }
            }
        } message: { target in
            Text(target.message)
        }
        .task(id: kvmDeviceManager.glkvmClient.map(ObjectIdentifier.init)) {
            await load()
        }
    }

    @ViewBuilder private var settingsLayout: some View {
        #if os(iOS)
        NavigationSplitView(preferredCompactColumn: $compactColumn) {
            List {
                ForEach(matchingPages) { item in
                    Button {
                        page = item
                        compactColumn = .detail
                    } label: {
                        Label(item.rawValue, systemImage: item.symbol)
                            .foregroundStyle(item == currentPage ? Color.accentColor : Color.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .accessibilityAddTraits(item == currentPage ? .isSelected : [])
                }
            }
            .listStyle(.sidebar)
            .overlay {
                if matchingPages.isEmpty { ContentUnavailableView.search(text: search) }
            }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search settings")
            .navigationTitle("Settings")
        } detail: {
            VStack(spacing: 0) {
                if busy { loadingStatus.padding(.vertical, 8) }
                settingsForm
            }
            .navigationTitle(currentPage?.rawValue ?? "Settings")
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationSplitViewStyle(.balanced)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if let errorMessage { errorBanner(errorMessage) }
                footer
            }
            .background(.bar)
        }
        .presentationSizing(.page)
        #elseif os(macOS)
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                sidebar
                Divider()
                VStack(spacing: 0) {
                    if let currentPage {
                        HStack {
                            Text(currentPage.rawValue).font(.title2.bold())
                            Spacer()
                            if busy {
                                ProgressView().controlSize(.small)
                                Text(isLoading ? "Loading…" : "Applying…")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 22)
                        .padding(.top, 20)
                        .padding(.bottom, 4)
                    }
                    settingsForm
                    if let errorMessage { errorBanner(errorMessage) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
            }
            Divider()
            footer
        }
        .frame(width: 756, height: 532)
        .background(Color(nsColor: .windowBackgroundColor))
        #endif
    }

    #if os(iOS)
    private var loadingStatus: some View {
        HStack {
            ProgressView().controlSize(.small)
            Text(isLoading ? "Loading…" : "Applying…").foregroundStyle(.secondary)
        }
    }
    #endif

    @ViewBuilder private var settingsForm: some View {
        if let currentPage {
            Form {
                switch currentPage {
                case .connections: connectionsPage
                case .keyboard: keyboardPage
                case .shortcuts: shortcutsPage
                case .mouse: remoteControls { mousePage }
                case .video: remoteControls { videoPage }
                case .audio: audioPage
                case .appearance: appearancePage
                case .hardware: hardwarePage
                }
            }
            .formStyle(.grouped)
            #if os(macOS)
            .scrollContentBackground(.hidden)
            #endif
            .toggleStyle(.switch)
            .id(currentPage)
        } else {
            ContentUnavailableView.search(text: search)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Image(systemName: connected ? "checkmark.circle.fill" : "circle.dotted")
                .foregroundStyle(connected ? Color.green : Color.secondary)
            Text(connected ? kvmDeviceManager.connectedDevice?.displayName ?? "Connected" : "No device connected")
                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Spacer()
            Button("Done") { isPresented = false }
                .buttonStyle(.borderedProminent)
                #if os(iOS)
                .keyboardShortcut(recordingShortcut == nil ? .cancelAction : nil)
                #else
                .keyboardShortcut(.cancelAction)
                #endif
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    #if os(macOS)
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Settings").font(.title2.bold()).padding(.top, 20).padding(.leading, 18)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search settings", text: $search)
                    .textFieldStyle(.plain)
                    .accessibilityLabel("Search settings")
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .accessibilityLabel("Clear search")
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
            .padding(.horizontal, 14)

            ScrollView {
                VStack(spacing: 4) {
                    ForEach(matchingPages) { item in
                        Button {
                            page = item
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: item.symbol)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.white)
                                    .frame(width: 24, height: 24)
                                    .background(item.color.gradient, in: RoundedRectangle(cornerRadius: 6))
                                Text(item.rawValue)
                                    .fontWeight(item == currentPage ? .semibold : .regular)
                                Spacer()
                            }
                            .padding(8)
                            .background(item == currentPage ? Color.accentColor.opacity(0.18) : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 9))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(item == currentPage ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 10)
            }
        }
        .frame(width: 202)
        .background(.regularMaterial)
    }
    #endif

    @ViewBuilder
    private func remoteControls<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        if connected && config != nil {
            content().disabled(isLoading || isApplying || isResetting)
        } else if !isLoading {
            Section {
                Label(connected ? "Device settings unavailable" : "Connect to a KVM to use these settings.",
                      systemImage: connected ? "exclamationmark.triangle" : "display.2")
                    .foregroundStyle(.secondary)
                if connected {
                    Button("Try Again") { Task { await load() } }
                } else {
                    Button("Connections") { search = ""; page = .connections }
                }
            }
        }
    }

    @ViewBuilder
    private func sectionFooter(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func errorBanner(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 6) {
                Text(message).lineLimit(3).textSelection(.enabled).help(message)
                HStack(spacing: 14) {
                    Button("Show History…") { showingErrorHistory = true }
                    Button("Copy") { Self.copyToClipboard(message) }
                }
                #if os(iOS)
                .buttonStyle(.borderless)
                #elseif os(macOS)
                .buttonStyle(.link)
                #endif
            }
            Spacer()
            Button { self.errorMessage = nil } label: { Image(systemName: "xmark") }
                .buttonStyle(.plain).accessibilityLabel("Dismiss error")
        }
        .padding(14).background(.orange.opacity(0.1))
    }

    private static func copyToClipboard(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    private var otherActiveDevice: KVMDevice? {
        guard let connected = kvmDeviceManager.connectedDevice, let selectedDevice,
              !connected.matches(host: selectedDevice.host, port: selectedDevice.port) else { return nil }
        return connected
    }

    @ViewBuilder private var connectionsPage: some View {
        Section("Connection") {
            HStack(spacing: 8) {
                Circle()
                    .fill(isConnected ? Color.green : Color.secondary)
                    .frame(width: 7, height: 7)
                Text(isConnected ? (kvmDeviceManager.connectedDevice?.displayName ?? "Connected") : isConnecting ? "Connecting…" : "Disconnected")
                    .foregroundStyle(isConnected ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if isConnected {
                    Button(otherActiveDevice.map { "Disconnect from \($0.displayName)" } ?? "Disconnect") {
                        onDisconnect()
                    }
                    #if os(iOS)
                    .buttonStyle(.borderless)
                    #endif
                    .disabled(isConnecting)
                    if otherActiveDevice != nil, let selected = selectedDevice {
                        Button("Switch to \(selected.displayName)") {
                            onConnect(selected)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isConnecting)
                    }
                } else if let device = selectedDevice {
                    Button(isConnecting ? "Connecting…" : "Connect") {
                        onConnect(device)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isConnecting)
                }
            }
        }
        Section("Devices") {
            HStack {
                Button {
                    kvmDeviceManager.scanForDevices()
                } label: {
                    Label(kvmDeviceManager.isScanning ? "Scanning…" : "Scan", systemImage: "arrow.clockwise")
                }
                .disabled(kvmDeviceManager.isScanning || isConnecting)
                Button {
                    showingAddDevice = true
                } label: {
                    Label("Add Device…", systemImage: "plus")
                }
                .disabled(isConnecting)
                Spacer()
            }
            #if os(iOS)
            .buttonStyle(.borderless)
            #endif
            if let savedDeviceAddress {
                Label("Saved \(savedDeviceAddress)", systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            ConnectionsDeviceControls(
                selectedDevice: $selectedDevice,
                devices: kvmDeviceManager.availableDevices,
                connectedDevice: kvmDeviceManager.connectedDevice,
                isScanning: kvmDeviceManager.isScanning,
                isConnecting: isConnecting,
                selectedDeviceHasSavedPassword: selectedDevice.map { kvmDeviceManager.hasSavedPassword(for: $0) } ?? false,
                onForgetSelectedDevice: onForgetDevice,
                onForgetSelectedPassword: { device in
                    kvmDeviceManager.forgetSavedPassword(for: device)
                },
                selectedDeviceHasSavedRemoteLoginPassword: selectedDevice.map { kvmDeviceManager.hasSavedRemoteLoginPassword(for: $0) } ?? false,
                onForgetSelectedRemoteLoginPassword: { device in
                    kvmDeviceManager.forgetRemoteLoginPassword(for: device)
                },
                onRequestEditRemoteLoginPassword: { device in
                    editingRemoteLoginPasswordDevice = device
                }
            )
        }
        if isConnected {
            Section("Stream") {
                ConnectionStatisticsView(isRenderingPaused: isRenderingPaused)
            }
        }
    }

    @ViewBuilder private var keyboardPage: some View {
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
            #if os(iOS)
            Text("Control from this iPad")
            #elseif os(macOS)
            Text("Control from this Mac")
            #endif
        } footer: {
            #if os(iOS)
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

    @ViewBuilder private var shortcutsPage: some View {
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
        #elseif os(iOS)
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

    @ViewBuilder private var mousePage: some View {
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

    private func integerSetting(_ title: String, _ path: WritableKeyPath<GLKVMSystemConfig, Int>,
                            _ fallback: Int, _ range: ClosedRange<Int>) -> some View {
        let value = configBinding(get: { $0[keyPath: path] },
                                  set: { $0[keyPath: path] = min(range.upperBound, max(range.lowerBound, $1)) },
                                  defaultValue: fallback)
        return LabeledContent(title) {
            TextField(title, value: value, formatter: integerFormatter)
                .labelsHidden().textFieldStyle(.roundedBorder)
                .frame(width: 64).multilineTextAlignment(.trailing)
            Stepper(title, value: value, in: range).labelsHidden()
        }
    }

    @ViewBuilder private var videoPage: some View {
        @Bindable var powerProfile = powerProfile
        Section {
            Picker("Processing", selection: configBinding(
                get: { $0.videoProcessing },
                set: { $0.videoProcessing = $1 },
                defaultValue: "low_latency_first"
            )) {
                if let mode = config?.videoProcessing, !processingOptions.contains(where: { $0.0 == mode }) {
                    Text("Device default").tag(mode)
                }
                ForEach(processingOptions, id: \.0) { value, label in Text(label).tag(value) }
            }
            Picker("Quality", selection: Binding(
                get: { selectedVideoQualityPreset },
                set: { value in
                    guard value != selectedVideoQualityPreset else { return }
                    selectedVideoQualityPreset = value
                    Task { await applyVideoQualityPreset(value) }
                }
            )) {
                Text("Low · 0.5 Mbps").tag(0)
                Text("Medium · 2 Mbps").tag(1)
                Text("High · 5 Mbps").tag(2)
                Text("Ultra · 8 Mbps").tag(3)
                Text("Maximum · 20 Mbps").tag(videoQualityInsaneTag)
                Text("Custom").tag(videoQualityCustomTag)
            }
            .disabled(busy)
        } header: {
            Text("Streaming")
        } footer: {
            sectionFooter("Low latency favors a fast response. Higher quality uses more bandwidth. Choose Custom to adjust frame rate and encoding.")
        }
        if selectedVideoQualityPreset == videoQualityCustomTag { customStream }
        Section("Display") {
            Picker("Orientation", selection: configBinding(
                get: { $0.orientation }, set: { $0.orientation = $1 }, defaultValue: 0
            )) {
                ForEach([0, 90, 180, 270], id: \.self) { Text("\($0)°").tag($0) }
            }
            Toggle("Show cursor", isOn: configBinding(
                get: { $0.showCursor }, set: { $0.showCursor = $1 }, defaultValue: true
            ))
            HStack(spacing: 12) {
                Image(systemName: "display").font(.title3).foregroundStyle(Color.accentColor)
                    .frame(width: 32, height: 32)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Display profile (EDID)").fontWeight(.medium)
                    Text(DisplayProfile.summary(for: currentEdid)).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Choose Profile…", action: openDisplayProfiles)
                    .help("Choose the display that the remote computer detects")
            }
            .disabled(busy)
        }
        Section {
            Toggle("Reduce KVM frame rate in Low Power Mode", isOn: $powerProfile.throttleKVMOnLowPower)
        } header: {
            Text("Power")
        } footer: {
            sectionFooter("Lowers KVM frame rate and bitrate during Low Power Mode or high thermal pressure and restores them automatically.")
        }
    }

    private var customStream: some View {
        Section("Custom encoding") {
            streamNumber("Frame rate (fps)", .fps, $streamerDesiredFpsText, $streamerDesiredFps,
                         (streamerLimits?.desiredFps.min ?? 1)...(streamerLimits?.desiredFps.max ?? 60))
            streamNumber("Quality", .quality, $streamerQualityText, $streamerQuality, 0...100)
                .disabled(streamerFeatures?.quality == false)
            streamNumber("Bitrate (kbps)", .bitrate, $streamerH264BitrateText, $streamerH264Bitrate,
                         (streamerLimits?.h264Bitrate.min ?? 100)...(streamerLimits?.h264Bitrate.max ?? 20000))
                .disabled(streamerFeatures?.h264 == false)
            streamNumber("Keyframe interval (GOP)", .gop, $streamerH264GopText, $streamerH264Gop,
                         (streamerLimits?.h264Gop.min ?? 1)...(streamerLimits?.h264Gop.max ?? 300))
                .disabled(streamerFeatures?.h264 == false)
            Toggle("Zero delay", isOn: Binding(get: { streamerZeroDelay }, set: {
                streamerZeroDelay = $0
                scheduleStreamerApply()
            }))
            .disabled(streamerFeatures?.zeroDelay == false)
            Picker("Resolution", selection: streamerResolutionSelection) {
                Text("Automatic").tag("")
                ForEach(["1920x1080", "1600x900", "1280x720", "1024x768"], id: \.self) { Text($0).tag($0) }
                Text("Custom").tag("custom")
            }
            .disabled(streamerFeatures?.resolution == false)
            if streamerResolutionSelection.wrappedValue == "custom" {
                TextField("Custom resolution", text: $streamerResolution, prompt: Text("1920x1080"))
                    .textFieldStyle(.roundedBorder).focused($focusedStreamerField, equals: .resolution)
                    .disabled(streamerFeatures?.resolution == false)
                    .onSubmit { focusedStreamerField = nil }
            }
        }
        .disabled(streamerState == nil)
        .onChange(of: focusedStreamerField) { old, new in
            if old != nil, old != new { commitStreamerEditsAndApplyIfNeeded() }
        }
        .onDisappear {
            if focusedStreamerField != nil { commitStreamerEditsAndApplyIfNeeded() }
        }
    }

    private func streamNumber(_ title: String, _ field: StreamerField, _ draft: Binding<String>,
                              _ number: Binding<Int>, _ range: ClosedRange<Int>) -> some View {
        LabeledContent(title) {
            TextField(title, text: draft).labelsHidden()
                .frame(width: 82).textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .focused($focusedStreamerField, equals: field)
                .onSubmit { focusedStreamerField = nil }
            Stepper(title, value: Binding(get: { number.wrappedValue }, set: {
                number.wrappedValue = $0
                draft.wrappedValue = String($0)
                scheduleStreamerApply()
            }), in: range).labelsHidden().disabled(focusedStreamerField == field)
        }
    }

    @ViewBuilder private var audioPage: some View {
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
            #if os(iOS)
            Text("Listen on this iPad")
            #elseif os(macOS)
            Text("Listen on this Mac")
            #endif
        }
        Section("Send to the remote computer") {
            if let notice = webRTCManager.audioNotice { Text(notice).foregroundStyle(.secondary) }
            ConnectionAudioToggle(title: "Share microphone", manager: webRTCManager, device: settingsDevice, microphone: true)
            #if os(iOS)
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
            #elseif os(iOS)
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
    #endif

    @ViewBuilder private var appearancePage: some View {
        Section {
            Picker("Appearance", selection: $appAppearance) {
                ForEach(appAppearanceOptions, id: \.0) { value, label in Text(label).tag(value) }
            }
            .pickerStyle(.segmented)
        } header: {
            #if os(iOS)
            Text("Overlook on this iPad")
            #elseif os(macOS)
            Text("Overlook on this Mac")
            #endif
        }
        remoteControls {
            Section("KVM web interface") {
                Picker("Color mode", selection: configBinding(
                    get: { $0.themeMode }, set: { $0.themeMode = $1 }, defaultValue: "0"
                )) {
                    if let mode = config?.themeMode, !themeOptions.contains(where: { $0.0 == mode }) {
                        Text(mode == "auto" ? "Automatic" : "Device default").tag(mode)
                    }
                    ForEach(themeOptions, id: \.0) { value, label in Text(label).tag(value) }
                }
            }
        }
    }

    @ViewBuilder private var hardwarePage: some View {
        if let device = kvmDeviceManager.connectedDevice {
            Section("Connected KVM & Hardware Info") {
                LabeledContent("Name", value: device.displayName).textSelection(.enabled)
                LabeledContent("Address", value: device.connectionString).textSelection(.enabled)
                if let fingerprint = DeviceCertificatePins.pin(host: device.host, port: device.port)
                    ?? kvmDeviceManager.glkvmClient?.serverCertificateFingerprint {
                    #if os(iOS)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("TLS Fingerprint")
                        Text(fingerprint).font(.footnote.monospaced()).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    #elseif os(macOS)
                    LabeledContent("TLS Fingerprint", value: DeviceCertificatePins.shortForm(fingerprint))
                        .textSelection(.enabled)
                        .help(fingerprint)
                    #endif
                }
                if let platformSummary = hardwarePlatformSummary {
                    LabeledContent("Platform / Model", value: platformSummary).textSelection(.enabled)
                }
                if let temp = deviceInfo?.socTemperatureC {
                    LabeledContent("SoC temperature", value: "\(temp.formatted(.number.precision(.fractionLength(0...1)))) °C")
                }
                if let fanSummary = hardwareFanSummary {
                    LabeledContent("Fan", value: fanSummary)
                }
                if let kvmd = deviceInfo?.kvmdVersion {
                    LabeledContent("kvmd version", value: kvmd).textSelection(.enabled)
                }
                if let streamer = deviceInfo?.streamerVersion {
                    LabeledContent("Streamer version", value: streamer).textSelection(.enabled)
                }
                if let uptime = deviceInfo?.uptimeSeconds {
                    LabeledContent("Uptime", value: formattedUptime(uptime))
                }
                HStack {
                    Spacer()
                    Button {
                        Task { await load() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(busy)
                }
            }
        }
        remoteControls {
            Section("USB HID Hardware") {
                if let hid = hidState {
                    let status = hidStatusDisplay(hid)
                    LabeledContent("HID status") {
                        statusBadge(status.text, tint: status.tint)
                    }
                    LabeledContent("Lock LEDs") {
                        HStack(spacing: 6) {
                            statusBadge("Caps", tint: hid.keyboard.leds.caps ? .green : .secondary)
                            statusBadge("Num", tint: hid.keyboard.leds.num ? .green : .secondary)
                            statusBadge("Scroll", tint: hid.keyboard.leds.scroll ? .green : .secondary)
                        }
                    }
                    Toggle("USB HID connected", isOn: Binding(
                        get: { hid.connected ?? hid.online },
                        set: { newValue in
                            Task {
                                await performHardwareAction(
                                    errorPrefix: "Failed to update USB HID connection",
                                    action: { try await $0.setHidConnected(newValue) },
                                    refresh: refreshHidState
                                )
                            }
                        }
                    ))
                    .disabled(busy || hid.busy)
                    hidOutputPicker("Keyboard output mode", outputs: hid.keyboard.outputs, paramKey: "keyboard_output")
                        .disabled(busy || hid.busy)
                    hidOutputPicker("Mouse output mode", outputs: hid.mouse.outputs, paramKey: "mouse_output")
                        .disabled(busy || hid.busy)
                    Toggle("Hardware mouse jiggler", isOn: Binding(
                        get: { hid.jiggler.active },
                        set: { newValue in
                            Task {
                                await performHardwareAction(
                                    errorPrefix: "Failed to update mouse jiggler",
                                    action: { try await $0.setHIDParams(["jiggler": newValue ? "true" : "false"]) },
                                    refresh: refreshHidState
                                )
                            }
                        }
                    ))
                    .disabled(busy || hid.busy || !hid.jiggler.enabled)
                    if hid.jiggler.enabled || hid.jiggler.interval != nil {
                        LabeledContent("Interval (s)") {
                            TextField("Interval (s)", value: $hidJigglerInterval, formatter: integerFormatter)
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 64)
                                .multilineTextAlignment(.trailing)
                                .onSubmit { applyJigglerInterval(hidJigglerInterval) }
                            Stepper("Interval (s)", value: Binding(
                                get: { hidJigglerInterval },
                                set: { applyJigglerInterval($0) }
                            ), in: 1...3600)
                            .labelsHidden()
                        }
                        .disabled(busy || hid.busy || !hid.jiggler.enabled)
                    }
                } else {
                    Text("USB HID hardware status unavailable.")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Video & Capture Hardware") {
                Picker("Video transfer mode", selection: configBinding(
                    get: { $0.videoMode },
                    set: { $0.videoMode = $1 },
                    defaultValue: ""
                )) {
                    Text("Device default").tag("")
                    if let mode = config?.videoMode, !mode.isEmpty,
                       !videoModeOptions.contains(where: { $0.0 == mode }) {
                        Text("Device value (\(mode))").tag(mode)
                    }
                    ForEach(videoModeOptions, id: \.0) { value, label in
                        Text(label).tag(value)
                    }
                }
                LabeledContent("H.264", value: capabilityLabel(streamerFeatures?.h264))
                LabeledContent("Zero delay", value: capabilityLabel(streamerFeatures?.zeroDelay))
                LabeledContent("Dynamic resolution", value: capabilityLabel(streamerFeatures?.resolution))
                LabeledContent("Quality", value: capabilityLabel(streamerFeatures?.quality))
                LabeledContent("Active resolution", value: activeResolutionText)
            }
            Section("Virtual Storage & ATX Power") {
                if let msd = msdSummary {
                    let status = msdStatusDisplay(msd)
                    LabeledContent("MSD status") {
                        statusBadge(status.text, tint: status.tint)
                    }
                    if let image = msd.image {
                        LabeledContent("Mounted image", value: image).textSelection(.enabled)
                    }
                    if let storage = msdStorageSummary(msd) {
                        LabeledContent("Storage", value: storage)
                    }
                } else {
                    LabeledContent("Virtual storage (MSD)", value: "Unavailable")
                        .foregroundStyle(.secondary)
                }
                if let atx = atxState {
                    let status = atxStatusDisplay(atx)
                    LabeledContent("ATX status") {
                        statusBadge(status.text, tint: status.tint)
                    }
                    LabeledContent("Power LED", value: atxPowerLEDLabel(atx))
                } else {
                    LabeledContent("ATX power", value: "Unavailable")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Accessories & GPIO") {
                integerSetting("Fingerbot strength", \.fingerbotStrength, 0, 0...100)
                if let gpio = gpioState {
                    ForEach(gpio.inputs) { input in
                        let status = gpioInputStatusDisplay(input)
                        LabeledContent(input.name) {
                            statusBadge(status.text, tint: status.tint)
                        }
                    }
                    ForEach(gpio.outputs) { output in
                        LabeledContent(output.name) {
                            HStack(spacing: 10) {
                                if output.supportsPulse {
                                    Button("Pulse") {
                                        Task {
                                            await performHardwareAction(
                                                errorPrefix: "Failed to pulse \(output.name)",
                                                action: { try await $0.pulseGpio(channel: output.channel, delay: output.pulseDelay) },
                                                refresh: refreshGpioState
                                            )
                                        }
                                    }
                                    .disabled(busy || !output.online || output.busy)
                                }
                                if output.supportsSwitch {
                                    Toggle(output.name, isOn: Binding(
                                        get: { output.state ?? false },
                                        set: { newValue in
                                            Task {
                                                await performHardwareAction(
                                                    errorPrefix: "Failed to switch \(output.name)",
                                                    action: { try await $0.setGpioSwitch(channel: output.channel, state: newValue) },
                                                    refresh: refreshGpioState
                                                )
                                            }
                                        }
                                    ))
                                    .labelsHidden()
                                    .disabled(busy || !output.online || output.busy)
                                }
                            }
                        }
                    }
                }
            }
            if !diagnosticScalarConfigEntries.isEmpty {
                Section("Device Config Diagnostics") {
                    ForEach(diagnosticScalarConfigEntries, id: \.key) { entry in
                        LabeledContent(entry.key, value: entry.value)
                            .textSelection(.enabled)
                    }
                }
            }
            Section {
                Button("Reset HID…") { pendingReset = .hid }.disabled(busy)
                Button("Reset Video Streamer…") { pendingReset = .streamer }.disabled(busy)
                Button("Reset Virtual Storage…") { pendingReset = .msd }.disabled(busy)
                Button("Reset Input and Video…") { pendingReset = .inputAndVideo }.disabled(busy)
            } header: {
                Text("Maintenance & Troubleshooting")
            } footer: {
                sectionFooter("Restart individual KVM subsystems if input, video, or virtual storage stops responding. The remote computer will stay on.")
            }
        }
        if !errorHistory.isEmpty {
            Section { Button("Show Error History…") { showingErrorHistory = true } }
        }
    }

    private func applyVideoQualityPreset(_ preset: Int) async {
        guard preset != videoQualityCustomTag else { return }
        guard kvmDeviceManager.glkvmClient != nil else { return }

        var params: [String: String] = [:]
        var streamQuality: Int? = nil

        switch preset {
        case 0:
            params = ["h264_bitrate": "500", "h264_gop": "30"]
            streamQuality = 0
        case 1:
            params = ["h264_bitrate": "2000", "h264_gop": "30"]
            streamQuality = 1
        case 2:
            params = ["h264_bitrate": "5000", "h264_gop": "60"]
            streamQuality = 2
        case 3:
            params = ["h264_bitrate": "8000", "h264_gop": "60"]
            streamQuality = 3
        case videoQualityInsaneTag:
            params = ["quality": "100", "h264_bitrate": "20000", "h264_gop": "60"]
            streamQuality = 3
        default:
            return
        }

        _ = await sendStreamerParams(params, errorPrefix: "Failed to apply quality preset")
        if let streamQuality {
            updateConfig { $0.streamQuality = streamQuality }
        }
    }

    private struct ErrorHistorySheet: View {
        @Environment(\.dismiss) private var dismiss
        let entries: [ErrorEntry]

        private static let dateFormatter: DateFormatter = {
            let df = DateFormatter()
            df.dateStyle = .short
            df.timeStyle = .medium
            return df
        }()

        var body: some View {
            VStack(alignment: .leading, spacing: 16) {
                SheetHeading(
                    title: "Error History",
                    symbol: "exclamationmark.triangle.fill",
                    detail: "\(entries.count) recorded \(entries.count == 1 ? "error" : "errors") from this session.",
                    size: .compact,
                    badgeStyle: AnyShapeStyle(Color.orange.gradient),
                    showsDivider: true
                )

                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(entries) { entry in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(Self.dateFormatter.string(from: entry.date))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text(entry.message)
                                    .font(.callout)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Divider()
                        }
                    }
                }

                PanelFooter {
                    Button("Copy Latest") {
                        if let latest = entries.first?.message { WebUISettingsPanel.copyToClipboard(latest) }
                    }
                    .disabled(entries.isEmpty)
                } actions: {
                    Button("Done") { dismiss() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding(24)
            #if os(iOS)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .presentationSizing(.form)
            #elseif os(macOS)
            .frame(width: 520, height: 380)
            #endif
        }
    }

    @MainActor
    private func recordError(_ message: String) {
        errorMessage = message
        errorHistory.insert(ErrorEntry(date: Date(), message: message), at: 0)
        if errorHistory.count > 50 {
            errorHistory.removeLast(errorHistory.count - 50)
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

    private func optionalLoad<T: Sendable>(_ operation: @Sendable () async throws -> T) async -> T? {
        do {
            return try await operation()
        } catch {
            return nil
        }
    }

    @MainActor private func load() async {
        let client = kvmDeviceManager.glkvmClient
        let pendingApply = applyTask
        applyTask = nil
        pendingApply?.cancel()
        let pendingStreamer = applyStreamerTask
        applyStreamerTask = nil
        pendingStreamer?.cancel()

        if let client, loadedClientID == ObjectIdentifier(client) {
            isLoading = true
            await pendingApply?.value
            await pendingStreamer?.value
            guard !Task.isCancelled, client === kvmDeviceManager.glkvmClient else {
                isLoading = false
                return
            }
            if let config, let deviceConfig, config != deviceConfig {
                await apply(to: client)
            }
            if hasPendingStreamerApply, streamerState != nil {
                hasPendingStreamerApply = false
                await applyStreamerParams()
            }
            guard !Task.isCancelled, client === kvmDeviceManager.glkvmClient else {
                isLoading = false
                return
            }
        } else {
            hasPendingStreamerApply = false
        }

        loadedClientID = nil
        config = nil
        deviceConfig = nil
        isLoading = false
        pendingReset = nil
        customResolution = false
        profileEditor = nil
        currentEdid = ""
        deviceInfo = nil
        hidState = nil
        msdSummary = nil
        gpioState = nil
        atxState = nil
        storedSystemConfig = nil
        guard let client else {
            keymaps = nil
            streamerState = nil
            selectedVideoQualityPreset = 1
            hidJigglerInterval = 60
            return
        }
        isLoading = true
        do {
            async let keymaps = client.getHidKeymaps()
            async let streamer = client.getStreamerState()
            async let infoTask = optionalLoad { try await client.getDeviceInfo() }
            async let hidTask = optionalLoad { try await client.getHidHardwareState() }
            async let msdTask = optionalLoad { try await client.getMsdHardwareSummary() }
            async let gpioTask = optionalLoad { try await client.getGpioState() }
            async let atxTask = optionalLoad { try await client.getAtxState() }
            async let storedConfigTask = optionalLoad { try await client.getStoredSystemConfig() }

            let config = try await client.getSystemConfig()
            let km = try await keymaps
            let st = try await streamer
            let edidValue = try await client.getEDID()
            let info = await infoTask
            let hid = await hidTask
            let msd = await msdTask
            let gpio = await gpioTask
            let atx = await atxTask
            let stored = await storedConfigTask
            guard !Task.isCancelled, client === kvmDeviceManager.glkvmClient else { return }

            self.loadedClientID = ObjectIdentifier(client)
            self.config = config
            self.deviceConfig = config
            inputManager.setGLKVMAbsoluteMouseMode(config.isAbsoluteMouse)
            inputManager.setDeviceKeymap(config.keymap)
            self.keymaps = km
            self.streamerState = st
            self.currentEdid = edidValue
            self.deviceInfo = info
            self.hidState = hid
            syncHidDraft(from: hid)
            self.msdSummary = msd
            self.gpioState = gpio
            self.atxState = atx
            self.storedSystemConfig = stored
            if let params = st.params,
               params.h264Bitrate == 20000,
               params.h264Gop == 60,
               params.quality == 100 {
                selectedVideoQualityPreset = videoQualityInsaneTag
            } else if (0...3).contains(config.streamQuality) {
                selectedVideoQualityPreset = config.streamQuality
            } else {
                selectedVideoQualityPreset = videoQualityCustomTag
            }
            syncStreamerDraft(from: st)
            isLoading = false
        } catch {
            guard !Task.isCancelled, client === kvmDeviceManager.glkvmClient else { return }
            isLoading = false
            recordError("Failed to load settings: \(error)")
        }
    }

    @MainActor
    private func openDisplayProfiles() {
        let manager = kvmDeviceManager
        guard !busy, let client = manager.glkvmClient else { return }
        profileEditor = DisplayProfileEditor(
            current: currentEdid, read: { try await client.getEDID() },
            write: { try await client.setEDID($0) },
            isCurrent: { manager.glkvmClient === client },
            didRead: { currentEdid = $0 }
        )
    }

    @MainActor
    private func syncStreamerDraft(from state: GLKVMStreamerState?) {
        guard let params = state?.params else { return }

        if focusedStreamerField != nil { return }

        if let desiredFps = params.desiredFps { streamerDesiredFps = desiredFps }
        if let quality = params.quality { streamerQuality = quality }
        if let bitrate = params.h264Bitrate { streamerH264Bitrate = bitrate }
        if let gop = params.h264Gop { streamerH264Gop = gop }
        if let zeroDelay = params.zeroDelay { streamerZeroDelay = zeroDelay }
        streamerResolution = params.resolution ?? ""
        initialResolution = streamerResolution

        streamerDesiredFpsText = String(streamerDesiredFps)
        streamerQualityText = String(streamerQuality)
        streamerH264BitrateText = String(streamerH264Bitrate)
        streamerH264GopText = String(streamerH264Gop)
    }

    @MainActor
    private func scheduleStreamerApply() {
        let client = kvmDeviceManager.glkvmClient
        hasPendingStreamerApply = true
        applyStreamerTask?.cancel()
        applyStreamerTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, client === kvmDeviceManager.glkvmClient else { return }
            hasPendingStreamerApply = false
            await applyStreamerParams()
        }
    }

    @MainActor
    private func clampedStreamerValues(fps: Int, quality: Int, bitrate: Int, gop: Int) -> (fps: Int, quality: Int, bitrate: Int, gop: Int) {
        (
            fps: clamp(fps, min: streamerLimits?.desiredFps.min ?? 1, max: streamerLimits?.desiredFps.max ?? 60),
            quality: clamp(quality, min: 0, max: 100),
            bitrate: clamp(bitrate, min: streamerLimits?.h264Bitrate.min ?? 100, max: streamerLimits?.h264Bitrate.max ?? 20000),
            gop: clamp(gop, min: streamerLimits?.h264Gop.min ?? 1, max: streamerLimits?.h264Gop.max ?? 300)
        )
    }

    @MainActor
    private func sendStreamerParams(_ params: [String: String], errorPrefix: String) async -> Bool {
        guard let client = kvmDeviceManager.glkvmClient else { return false }
        isApplyingStreamer = true
        defer { isApplyingStreamer = false }

        do {
            try await client.setStreamerParams(params)
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, client === kvmDeviceManager.glkvmClient else { return true }
            let st = try? await client.getStreamerState()
            guard !Task.isCancelled, client === kvmDeviceManager.glkvmClient else { return true }
            streamerState = st
            syncStreamerDraft(from: st)
            return true
        } catch {
            guard !Task.isCancelled, client === kvmDeviceManager.glkvmClient else { return false }
            recordError("\(errorPrefix): \(error)")
            return false
        }
    }

    @MainActor
    private func applyStreamerParams() async {
        hasPendingStreamerApply = false
        guard streamerState != nil else { return }

        let features = streamerFeatures
        let clamped = clampedStreamerValues(
            fps: streamerDesiredFps,
            quality: streamerQuality,
            bitrate: streamerH264Bitrate,
            gop: streamerH264Gop
        )

        var params: [String: String] = ["desired_fps": String(clamped.fps)]

        if features?.quality != false {
            params["quality"] = String(clamped.quality)
        }

        if features?.h264 != false {
            params["h264_bitrate"] = String(clamped.bitrate)
            params["h264_gop"] = String(clamped.gop)
        }

        if features?.zeroDelay != false {
            params["zero_delay"] = streamerZeroDelay ? "true" : "false"
        }

        if features?.resolution != false {
            let trimmed = streamerResolution.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                params["resolution"] = trimmed
            }
        }

        _ = await sendStreamerParams(params, errorPrefix: "Failed to apply streamer params")
    }

    @MainActor
    private func commitStreamerEditsAndApplyIfNeeded() {
        let parsedFps = Int(streamerDesiredFpsText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? streamerDesiredFps
        let parsedQuality = Int(streamerQualityText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? streamerQuality
        let parsedBitrate = Int(streamerH264BitrateText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? streamerH264Bitrate
        let parsedGop = Int(streamerH264GopText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? streamerH264Gop

        let next = clampedStreamerValues(fps: parsedFps, quality: parsedQuality, bitrate: parsedBitrate, gop: parsedGop)

        let changed = next.fps != streamerDesiredFps || next.quality != streamerQuality ||
            next.bitrate != streamerH264Bitrate || next.gop != streamerH264Gop || streamerResolution != initialResolution
        streamerDesiredFps = next.fps
        streamerQuality = next.quality
        streamerH264Bitrate = next.bitrate
        streamerH264Gop = next.gop

        streamerDesiredFpsText = String(streamerDesiredFps)
        streamerQualityText = String(streamerQuality)
        streamerH264BitrateText = String(streamerH264Bitrate)
        streamerH264GopText = String(streamerH264Gop)

        if changed { scheduleStreamerApply() }
    }

    private var streamerResolutionSelection: Binding<String> {
        Binding(
            get: {
                if customResolution { return "custom" }
                let trimmed = streamerResolution.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { return "" }
                let presets: Set<String> = ["1920x1080", "1600x900", "1280x720", "1024x768"]
                if presets.contains(trimmed) {
                    return trimmed
                }
                return "custom"
            },
            set: { newValue in
                customResolution = newValue == "custom"
                if customResolution { return }
                streamerResolution = newValue
                scheduleStreamerApply()
            }
        )
    }

    private func clamp(_ value: Int, min: Int, max: Int) -> Int {
        if value < min { return min }
        if value > max { return max }
        return value
    }

    #if os(macOS)
    @MainActor
    private func refreshAudioDevices() {
        audioInputDevices = CoreAudioDevices.listInputDevices()
        audioOutputDevices = CoreAudioDevices.listOutputDevices()
    }
    #endif

    private func updateConfig(_ mutate: (inout GLKVMSystemConfig) -> Void) {
        guard var config else { return }
        mutate(&config)
        self.config = config
        scheduleApply()
    }

    private func scheduleApply() {
        let client = kvmDeviceManager.glkvmClient
        let previous = applyTask
        // Cancelling ends only the wait of a save that has not started. One that has started
        // runs to its end, so the next save is compared with what the device stores after it.
        previous?.cancel()
        applyTask = Task {
            try? await Task.sleep(nanoseconds: 150_000_000)
            await previous?.value
            guard !Task.isCancelled, let client else { return }
            await Task { await apply(to: client) }.value
        }
    }

    /// Saves what the page shows when the save starts.
    @MainActor private func apply(to client: GLKVMClient) async {
        guard client === kvmDeviceManager.glkvmClient, let config, let deviceConfig else { return }
        isApplying = true
        do {
            let updated = try await client.setSystemConfig(config, changedFrom: deviceConfig)
            isApplying = false
            // A reply that arrives after another KVM was connected belongs to the old one.
            guard client === kvmDeviceManager.glkvmClient else { return }
            self.deviceConfig = updated
            self.config = pageConfig(onTopOf: updated, sent: config)
            inputManager.setGLKVMAbsoluteMouseMode(updated.isAbsoluteMouse)
            inputManager.setDeviceKeymap(updated.keymap)
        } catch {
            // The request can have reached the device although its reply did not arrive. Ask
            // the device what it stores now, so the page shows that and the next save is
            // compared with it. If it cannot say, the page offers Try Again.
            let stored = try? await client.getSystemConfig()
            isApplying = false
            guard client === kvmDeviceManager.glkvmClient else { return }
            recordError("Failed to apply settings: \(error)")
            // The device did not answer, and a change made during this save still waits for
            // its own. That save tries again, compared with the last settings the device
            // reported, so it sends this change too.
            if stored == nil, self.config != config { return }
            self.deviceConfig = stored
            self.config = stored.map { pageConfig(onTopOf: $0, sent: config) }
            if let stored {
                inputManager.setGLKVMAbsoluteMouseMode(stored.isAbsoluteMouse)
                inputManager.setDeviceKeymap(stored.keymap)
            }
        }
    }

    /// What the page shows after a save: the device's settings, with a change made on the page
    /// while the save was under way put back on top. That change has its own save waiting, and
    /// only it is sent, so a setting changed elsewhere in the meantime is not written back.
    @MainActor private func pageConfig(onTopOf device: GLKVMSystemConfig, sent: GLKVMSystemConfig) -> GLKVMSystemConfig {
        guard let page = config, page != sent,
              let newer = try? page.changes(from: sent),
              let merged = try? device.applying(newer) else { return device }
        return merged
    }

    @MainActor private func performReset(_ target: HardwareResetTarget) async {
        guard let client = kvmDeviceManager.glkvmClient, !isResetting else { return }
        isResetting = true
        defer { isResetting = false }
        do {
            switch target {
            case .hid:
                try await client.resetHid()
            case .streamer:
                try await client.resetStreamer()
            case .msd:
                try await client.msdReset()
            case .inputAndVideo:
                try await client.resetHid()
                try await client.resetStreamer()
            }
            await refreshHardwareAfterReset(for: client, target: target)
        } catch {
            guard client === kvmDeviceManager.glkvmClient else { return }
            recordError("Failed to \(target.confirmLabel.lowercased()): \(error)")
        }
    }

    @MainActor private func performHardwareAction(
        errorPrefix: String,
        action: (GLKVMClient) async throws -> Void,
        refresh: (GLKVMClient) async -> Void
    ) async {
        guard let client = kvmDeviceManager.glkvmClient else { return }
        isUpdatingHardware = true
        defer { isUpdatingHardware = false }
        do {
            try await action(client)
            guard client === kvmDeviceManager.glkvmClient else { return }
            await refresh(client)
        } catch {
            guard client === kvmDeviceManager.glkvmClient else { return }
            await refresh(client)
            recordError("\(errorPrefix): \(error)")
        }
    }

    @MainActor private func refreshHidState(for client: GLKVMClient) async {
        guard let refreshed = await optionalLoad({ try await client.getHidHardwareState() }),
              client === kvmDeviceManager.glkvmClient else { return }
        hidState = refreshed
        syncHidDraft(from: refreshed)
    }

    @MainActor private func refreshGpioState(for client: GLKVMClient) async {
        guard let refreshed = await optionalLoad({ try await client.getGpioState() }),
              client === kvmDeviceManager.glkvmClient else { return }
        gpioState = refreshed
    }

    @MainActor private func refreshHardwareAfterReset(for client: GLKVMClient, target: HardwareResetTarget) async {
        switch target {
        case .hid:
            await refreshHidState(for: client)
        case .streamer:
            if let st = await optionalLoad({ try await client.getStreamerState() }), client === kvmDeviceManager.glkvmClient {
                streamerState = st
                syncStreamerDraft(from: st)
            }
        case .msd:
            if let msd = await optionalLoad({ try await client.getMsdHardwareSummary() }), client === kvmDeviceManager.glkvmClient {
                msdSummary = msd
            }
        case .inputAndVideo:
            await refreshHidState(for: client)
            if let st = await optionalLoad({ try await client.getStreamerState() }), client === kvmDeviceManager.glkvmClient {
                streamerState = st
                syncStreamerDraft(from: st)
            }
        }
    }

    @MainActor private func syncHidDraft(from hid: GLKVMHidState?) {
        if let interval = hid?.jiggler.interval, interval.isFinite {
            hidJigglerInterval = clamp(Int(interval.rounded()), min: 1, max: 3600)
        } else {
            hidJigglerInterval = 60
        }
    }

    @MainActor private func applyJigglerInterval(_ value: Int) {
        let clamped = clamp(value, min: 1, max: 3600)
        hidJigglerInterval = clamped
        Task {
            await performHardwareAction(
                errorPrefix: "Failed to update jiggler interval",
                action: { try await $0.setHIDParams(["jiggler_interval": String(clamped)]) },
                refresh: refreshHidState
            )
        }
    }

    @ViewBuilder
    private func hidOutputPicker(_ title: String, outputs: GLKVMHidState.Outputs, paramKey: String) -> some View {
        if !outputs.available.isEmpty {
            let active = outputs.active ?? ""
            Picker(title, selection: Binding(
                get: { active },
                set: { newValue in
                    guard !newValue.isEmpty, newValue != outputs.active else { return }
                    Task {
                        await performHardwareAction(
                            errorPrefix: "Failed to update \(title.lowercased())",
                            action: { try await $0.setHIDParams([paramKey: newValue]) },
                            refresh: refreshHidState
                        )
                    }
                }
            )) {
                if outputs.active == nil {
                    Text("Unspecified").tag("")
                } else if !active.isEmpty, !outputs.available.contains(active) {
                    Text(hidOutputLabel(active)).tag(active)
                }
                ForEach(outputs.available, id: \.self) { mode in
                    Text(hidOutputLabel(mode)).tag(mode)
                }
            }
        }
    }

    private func hidOutputLabel(_ mode: String) -> String {
        switch mode.lowercased() {
        case "usb": "USB"
        case "usb-rel", "usb_rel": "USB (Relative)"
        case "ps2": "PS/2"
        case "disabled": "Disabled"
        default: mode
        }
    }

    private func statusBadge(_ text: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(tint)
                .frame(width: 7, height: 7)
            Text(text)
        }
        .font(.callout)
        .foregroundStyle(tint == .secondary ? .secondary : .primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 2)
        .background(tint.opacity(0.14), in: Capsule())
    }

    private func capabilityLabel(_ supported: Bool?) -> String {
        switch supported {
        case true: "Supported"
        case false: "Unsupported"
        case nil: "Unknown"
        }
    }

    private var activeResolutionText: String {
        if let size = webRTCManager.videoSize {
            return "\(Int(size.width)) × \(Int(size.height))"
        }
        if let resolution = streamerState?.params?.resolution?.trimmingCharacters(in: .whitespacesAndNewlines),
           !resolution.isEmpty {
            return resolution
        }
        return streamerState == nil ? "Unavailable" : "Automatic"
    }

    private var hardwarePlatformSummary: String? {
        guard let deviceInfo else { return nil }
        var parts: [String] = []
        for candidate in [deviceInfo.model, deviceInfo.platform, deviceInfo.hardwareType] {
            guard let candidate, !parts.contains(candidate) else { continue }
            parts.append(candidate)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var hardwareFanSummary: String? {
        guard let fan = deviceInfo?.fan else { return nil }
        var parts: [String] = []
        if let enabled = fan.enabled {
            parts.append(enabled ? "On" : "Off")
        }
        if let status = fan.status {
            parts.append(status)
        }
        if let rpm = fan.rpm {
            parts.append("\(rpm) RPM")
        }
        if let speed = fan.speedPercent {
            parts.append("\(Int(speed.rounded()))%")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func formattedUptime(_ seconds: Double) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated))
    }

    private func hidStatusDisplay(_ hid: GLKVMHidState) -> (text: String, tint: Color) {
        if hid.busy { return ("Busy", .orange) }
        if hid.online { return ("Online", .green) }
        return ("Offline", .secondary)
    }

    private func msdStatusDisplay(_ msd: GLKVMMSDHardwareSummary) -> (text: String, tint: Color) {
        if !msd.online { return ("Offline", .secondary) }
        if !msd.enabled { return ("Disabled", .secondary) }
        if msd.busy { return ("Busy", .orange) }
        if msd.connected == true { return ("Mounted", .green) }
        return ("Enabled", .green)
    }

    private func msdStorageSummary(_ msd: GLKVMMSDHardwareSummary) -> String? {
        let sizeText = msd.storageSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let freeText = msd.storageFree.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        switch (freeText, sizeText) {
        case let (free?, size?): return "\(free) free of \(size)"
        case let (nil, size?): return size
        case let (free?, nil): return "\(free) free"
        case (nil, nil): return nil
        }
    }

    private func atxStatusDisplay(_ atx: ATXState) -> (text: String, tint: Color) {
        if !atx.enabled { return ("Disabled", .secondary) }
        if atx.busy { return ("Busy", .orange) }
        return ("Enabled", .green)
    }

    private func atxPowerLEDLabel(_ atx: ATXState) -> String {
        switch atx.poweredOn {
        case true: "On"
        case false: "Off"
        case nil: "Unknown"
        }
    }

    private func gpioInputStatusDisplay(_ input: GLKVMGpioChannel) -> (text: String, tint: Color) {
        guard input.online else { return ("Offline", .secondary) }
        switch input.state {
        case true: return ("Active", .green)
        case false: return ("Inactive", .secondary)
        case nil: return ("Unknown", .secondary)
        }
    }

    private var diagnosticScalarConfigEntries: [(key: String, value: String)] {
        guard let storedSystemConfig else { return [] }
        return storedSystemConfig
            .filter { !Self.excludedDiagnosticConfigKeys.contains($0.key) }
            .compactMap { key, rawValue in
                guard let formatted = scalarDisplayValue(rawValue) else { return nil }
                return (key: key, value: formatted)
            }
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
    }

    private func scalarDisplayValue(_ value: JSONValue) -> String? {
        switch value {
        case .bool(let flag): flag ? "True" : "False"
        case .int(let number): String(number)
        case .double(let number): number.formatted(.number.precision(.fractionLength(0...3)))
        case .string(let text): text.isEmpty ? "(empty)" : text
        case .null, .array, .object: nil
        }
    }

    private func configBinding<Value>(
        get: @escaping (GLKVMSystemConfig) -> Value,
        set: @escaping (inout GLKVMSystemConfig, Value) -> Void,
        defaultValue: Value
    ) -> Binding<Value> {
        Binding(
            get: { config.map(get) ?? defaultValue },
            set: { newValue in
                guard config != nil, !isLoading, !isApplying else { return }
                updateConfig { set(&$0, newValue) }
            }
        )
    }

}

#if os(iOS)
private struct SettingsAudioRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

private struct SettingsMicrophonePicker: View {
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
            #if canImport(WebRTC)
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
        } catch {
            onError(error)
        }
        refreshInputs()
    }
}
#endif

private struct RemoteKeyboardShortcutRow: View {
    @Environment(InputManager.self) var inputManager
    #if os(iOS)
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
                #if os(iOS)
                .buttonStyle(.borderless)
                #endif
                .frame(minWidth: 110)
                #if os(macOS)
                .help("Click to record a new shortcut")
                #endif
                .accessibilityLabel("\(action.title) shortcut")
                .accessibilityValue(isRecording ? "Recording" : shortcutLabel)
                #if os(iOS)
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
        #if os(iOS)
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
        #if os(iOS)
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

    #if os(iOS)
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

#if os(iOS)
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
