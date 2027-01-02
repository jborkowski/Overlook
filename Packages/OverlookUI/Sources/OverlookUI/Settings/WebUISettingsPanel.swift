import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS)
import UIKit
#endif
import OverlookFoundation
import OverlookDevice
import OverlookInput
import OverlookStreaming

enum SettingsPage: String, CaseIterable, Identifiable {
    case connections = "Connections"
    case keyboard = "Keyboard"
    case shortcuts = "Shortcuts"
    case mouse = "Mouse"
    case video = "Video"
    case audio = "Audio"
    case appearance = "Appearance"
    case hardware = "KVM Hardware"
    case systemMetrics = "System Metrics"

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
        case .systemMetrics: "gauge.with.dots.needle.67percent"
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
        case .systemMetrics: .mint
        }
    }

    private func keywords(isATXAvailable: Bool) -> String {
        switch self {
        case .connections: "device devices network saved add scan rename name address host port password forget startup automatically launch connect disconnect"
        case .keyboard: "capture exclusive control release escape accessibility paste layout colemak polish qwerty input frame border outline color colour opacity transparency"
        case .shortcuts: "copy clipboard paste record hotkey command insert delete keyboard actions"
        case .mouse:
            #if os(macOS)
            "control pointer mode absolute relative polling sensitivity natural scrolling rate direction jiggle gestures trackpad momentum zoom pan middle drag secondary click speed"
            #else
            "control pointer mode absolute relative polling sensitivity scrolling rate direction jiggle gestures touch trackpad momentum zoom pan middle drag secondary click speed hold"
            #endif
        case .video:
            #if os(visionOS)
            "screen display quality latency fps bitrate frame rate gop resolution orientation cursor edid hdmi streamer delay power low power thermal window size dynamic scaling resize fit to video presets compact desktop large cinema points pixels"
            #else
            "screen display quality latency fps bitrate frame rate gop resolution orientation cursor edid hdmi streamer delay power low power thermal"
            #endif
        case .audio: "sound speaker microphone mic input output playback reconnect"
        case .appearance: "theme light dark system color mode"
        case .hardware:
            isATXAvailable
                ? "device info platform model temperature fan hid led outputs keyboard control keymap jiggler video mode streamer msd virtual storage atx power gpio fingerbot strength reset restart troubleshooting maintenance errors history"
                : "device info platform model temperature fan hid led outputs keyboard control keymap jiggler video mode streamer msd virtual storage gpio fingerbot strength reset restart troubleshooting maintenance errors history"
        case .systemMetrics:
            "memory ram footprint cpu processor threads energy power watts thermal battery wakeups metrics diagnostics performance"
        }
    }

    static func matching(_ query: String, isATXAvailable: Bool = false, includeSystemMetrics: Bool = false) -> [Self] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return allCases.filter { page in
            if page == .systemMetrics && !includeSystemMetrics {
                return false
            }
            let index = page.rawValue + " " + page.keywords(isATXAvailable: isATXAvailable)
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
    var isATXAvailable: Bool = false
    var onATXStateUpdate: (@MainActor (ATXState?, GLKVMClient) -> Void)? = nil

    @State var recordingShortcut: RemoteKeyboardAction?
    @State var editingRemoteLoginPasswordDevice: KVMDevice?
    @State var showingAddDevice = false
    @State var savedDeviceAddress: String?

    @AppStorage(AppAppearance.storageKey) var appAppearance: String = AppAppearance.system.rawValue
    @AppStorage(SystemMetricsFeatureFlag.storageKey) var showSystemMetrics: Bool = false

    #if os(macOS)
    @AppStorage("overlook.audio.inputDeviceUID") var audioInputDeviceUID: String = ""
    @AppStorage("overlook.audio.outputDeviceUID") var audioOutputDeviceUID: String = ""
    #endif

    @State var config: GLKVMSystemConfig?
    /// The settings as the device last reported them. A save sends only what differs from these.
    @State var deviceConfig: GLKVMSystemConfig?
    @State var keymaps: GLKVMHidKeymapsState?
    @State var streamerState: GLKVMStreamerState?
    @State var deviceInfo: GLKVMDeviceInfo?
    @State var hidState: GLKVMHidState?
    @State var msdSummary: GLKVMMSDHardwareSummary?
    @State var gpioState: GLKVMGpioState?
    @State var atxState: ATXState?
    @State var storedSystemConfig: GLKVMJSONObject?
    @State var isLoading = false
    @State var isApplying = false
    @State var isApplyingStreamer = false
    @State var isUpdatingHardware = false
    @State var errorMessage: String?

    @State var errorHistory: [ErrorEntry] = []
    @State var showingErrorHistory: Bool = false

    @State var search = ""
    #if os(iOS) || os(visionOS)
    @State var compactColumn: NavigationSplitViewColumn = .detail
    #endif
    @State var profileEditor: DisplayProfileEditor?
    @State var pendingReset: HardwareResetTarget?
    @State var isResetting = false
    @State var customResolution = false
    @State var initialResolution = ""
    @State var hidJigglerInterval: Int = 60

    @State var currentEdid: String = ""

    @State var selectedVideoQualityPreset: Int = 1

    @State var applyTask: Task<Void, Never>?
    @State var applyStreamerTask: Task<Void, Never>?
    @State var loadedClientID: ObjectIdentifier?
    @State var hasPendingStreamerApply = false

    @State var streamerDesiredFps: Int = 30
    @State var streamerQuality: Int = 80
    @State var streamerH264Bitrate: Int = 2000
    @State var streamerH264Gop: Int = 30
    @State var streamerZeroDelay: Bool = false
    @State var streamerResolution: String = ""

    #if os(macOS)
    @State var audioInputDevices: [CoreAudioDeviceInfo] = []
    @State var audioOutputDevices: [CoreAudioDeviceInfo] = []
    #endif

    @State var streamerDesiredFpsText: String = ""
    @State var streamerQualityText: String = ""
    @State var streamerH264BitrateText: String = ""
    @State var streamerH264GopText: String = ""

    var streamerFeatures: GLKVMStreamerState.Features? { streamerState?.features }
    var streamerLimits: GLKVMStreamerState.Limits? { streamerState?.limits }

    enum StreamerField: Hashable {
        case fps
        case quality
        case bitrate
        case gop
        case resolution
    }

    @FocusState var focusedStreamerField: StreamerField?

    let processingOptions: [(String, String)] = [
        ("low_latency_first", "Low latency"),
        ("quality_first", "Smart"),
    ]

    let videoQualityCustomTag: Int = -1
    let videoQualityInsaneTag: Int = 4

    let integerFormatter: NumberFormatter = {
        let nf = NumberFormatter()
        nf.numberStyle = .none
        nf.generatesDecimalNumbers = false
        return nf
    }()

    let reverseScrollingOptions: [(String, String)] = [
        ("STANDARD", "Standard"),
        ("VERTICAL", "Vertical"),
        ("HORIZONTAL", "Horizontal"),
        ("BOTH", "Both"),
    ]

    let videoModeOptions: [(String, String)] = [
        ("webrtc", "WebRTC"),
        ("direct", "Direct"),
        ("mjpeg", "MJPEG"),
    ]

    private var effectiveATXAvailable: Bool {
        if let atxState {
            return atxState.isBoardAvailable
        }
        return isATXAvailable && loadedClientID == nil
    }

    var matchingPages: [SettingsPage] {
        SettingsPage.matching(
            search,
            isATXAvailable: effectiveATXAvailable,
            includeSystemMetrics: showSystemMetrics
        )
    }
    var currentPage: SettingsPage? {
        matchingPages.contains(page) ? page : matchingPages.first
    }
    var connected: Bool {
        kvmDeviceManager.connectedDevice != nil && kvmDeviceManager.glkvmClient != nil
    }
    var busy: Bool { isLoading || isApplying || isApplyingStreamer || isUpdatingHardware || isResetting }
    var liveSettingsDevice: KVMDevice? {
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
        #if os(iOS) || os(visionOS)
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

    #if os(iOS) || os(visionOS)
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
                case .mouse: mousePage
                case .video:
                    #if os(visionOS)
                    Section("Window Size") {
                        VisionWindowSizeControls()
                    }
                    #endif
                    remoteControls { videoPage }
                case .audio: audioPage
                case .appearance: appearancePage
                case .hardware: hardwarePage
                case .systemMetrics: SystemMetricsSubscreen()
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
                #if os(iOS) || os(visionOS)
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
    func remoteControls<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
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
    func sectionFooter(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    func integerSetting(_ title: String, _ path: WritableKeyPath<GLKVMSystemConfig, Int>,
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

    func statusBadge(_ text: String, tint: Color) -> some View {
        Self.statusBadge(text, tint: tint)
    }

    @ViewBuilder
    static func statusBadge(_ text: String, tint: Color) -> some View {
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

    func optionalLoad<T: Sendable>(_ operation: @Sendable () async throws -> T) async -> T? {
        do {
            return try await operation()
        } catch {
            return nil
        }
    }

    @MainActor func load() async {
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
            onATXStateUpdate?(atx, client)
        } catch {
            guard !Task.isCancelled, client === kvmDeviceManager.glkvmClient else { return }
            isLoading = false
            recordError("Failed to load settings: \(error)")
        }
    }

    func clamp(_ value: Int, min: Int, max: Int) -> Int {
        if value < min { return min }
        if value > max { return max }
        return value
    }

    func updateConfig(_ mutate: (inout GLKVMSystemConfig) -> Void) {
        guard var config else { return }
        mutate(&config)
        self.config = config
        scheduleApply()
    }

    func scheduleApply() {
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
    @MainActor func apply(to client: GLKVMClient) async {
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

    func configBinding<Value>(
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
