import SwiftUI
import OverlookFoundation
import OverlookDevice
import OverlookInput
import OverlookStreaming

/// The title bar and the floating full-screen controls share the same actions and state.
struct ContentControlBar: View {
    enum Layout: String {
        case labeled, compact, icons, menu, minimal

        init(width: CGFloat) {
            // Reserve space for the traffic lights, the device name and live statistics.
            switch width {
            case 1140...: self = .labeled
            case 790...: self = .compact
            case 620...: self = .icons
            case 380...: self = .menu
            default: self = .minimal
            }
        }
    }

    enum Action: CaseIterable {
        case devices
        #if os(macOS)
        case fit
        #else
        case keyboard
        #if os(visionOS)
        case nextPinchRightClick
        #endif
        #endif
        case clean, typeClipboard, typeRemotePassword, copyText, viewOnly, audio, media, power, settings

        var title: String {
            switch self {
            case .devices: "Connections"
            #if os(macOS)
            case .fit: "Fit"
            #else
            case .keyboard: "Keyboard"
            #if os(visionOS)
            case .nextPinchRightClick: "Next Pinch Right-Click"
            #endif
            #endif
            case .clean: "Clean View"
            case .typeClipboard: RemoteKeyboardAction.paste.title
            case .typeRemotePassword: "Type Login Password"
            case .copyText: RemoteKeyboardAction.copyScreenText.title
            case .viewOnly: "View Only"
            case .audio: "Audio"
            case .media: "Virtual Media"
            case .power: "Power Controls"
            case .settings: "Settings"
            }
        }

        var symbol: String {
            switch self {
            case .devices: "display.2"
            #if os(macOS)
            case .fit: "arrow.up.left.and.arrow.down.right"
            #else
            case .keyboard: "keyboard"
            #if os(visionOS)
            case .nextPinchRightClick: "contextualmenu.and.cursorarrow"
            #endif
            #endif
            case .clean: "rectangle.dashed"
            case .typeClipboard: "keyboard"
            case .typeRemotePassword: "person.badge.key"
            case .copyText: "text.viewfinder"
            case .viewOnly: "eye"
            case .audio: "speaker.wave.2"
            case .media: "externaldrive"
            case .power: "power"
            case .settings: "gearshape"
            }
        }
    }

    let layout: Layout
    let fullscreen: Bool
    let connected: Bool
    let connecting: Bool
    let reconnecting: Bool
    @Binding var showingConnections: Bool
    @Binding var showingAudio: Bool
    let canFit: Bool
    let selectingText: Bool
    let viewOnly: Bool
    let canTypeClipboard: Bool
    let canTypeRemotePassword: Bool
    let canCopyScreenText: Bool
    let shortcuts: RemoteKeyboardShortcuts
    let microphoneOn: Bool
    let canOpenDeviceTools: Bool
    let showsPowerControls: Bool
    #if os(visionOS)
    @Environment(VisionKeyboardStatus.self) private var keyboardStatus
    private var nextPinchRightClick = false
    private var onPaste: ((String) -> Void)?
    #endif
    let connectionsPopoverContent: () -> AnyView
    let audioPopoverContent: () -> AnyView
    let perform: (Action) -> Void

    init<ConnectionsPopover: View, AudioPopover: View>(
        layout: Layout,
        fullscreen: Bool,
        connected: Bool,
        connecting: Bool,
        reconnecting: Bool,
        showingConnections: Binding<Bool>,
        showingAudio: Binding<Bool>,
        canFit: Bool,
        selectingText: Bool,
        viewOnly: Bool,
        canTypeClipboard: Bool,
        canTypeRemotePassword: Bool,
        canCopyScreenText: Bool,
        shortcuts: RemoteKeyboardShortcuts,
        microphoneOn: Bool,
        canOpenDeviceTools: Bool,
        showsPowerControls: Bool = false,
        @ViewBuilder connectionsPopoverContent: @escaping () -> ConnectionsPopover,
        @ViewBuilder audioPopoverContent: @escaping () -> AudioPopover,
        perform: @escaping (Action) -> Void
    ) {
        self.layout = layout
        self.fullscreen = fullscreen
        self.connected = connected
        self.connecting = connecting
        self.reconnecting = reconnecting
        self._showingConnections = showingConnections
        self._showingAudio = showingAudio
        self.canFit = canFit
        self.selectingText = selectingText
        self.viewOnly = viewOnly
        self.canTypeClipboard = canTypeClipboard
        self.canTypeRemotePassword = canTypeRemotePassword
        self.canCopyScreenText = canCopyScreenText
        self.shortcuts = shortcuts
        self.microphoneOn = microphoneOn
        self.canOpenDeviceTools = canOpenDeviceTools
        self.showsPowerControls = showsPowerControls
        self.connectionsPopoverContent = { AnyView(connectionsPopoverContent()) }
        self.audioPopoverContent = { AnyView(audioPopoverContent()) }
        self.perform = perform
    }

    #if os(visionOS)
    func visionControls(nextPinchRightClick: Bool, onPaste: @escaping (String) -> Void) -> Self {
        var copy = self
        copy.nextPinchRightClick = nextPinchRightClick
        copy.onPaste = onPaste
        return copy
    }
    #endif

    #if os(macOS)
    static func macOSWideClusters(fullscreen: Bool, showsPowerControls: Bool) -> [[Action]] {
        var cluster2: [Action] = [.fit]
        if !fullscreen { cluster2.append(.clean) }
        cluster2.append(contentsOf: [.typeClipboard, .viewOnly])

        var cluster3: [Action] = [.audio, .media]
        if showsPowerControls { cluster3.append(.power) }
        cluster3.append(.settings)

        return [[.devices], cluster2, cluster3]
    }

    static func macOSCompactMenuActions(fullscreen: Bool, showsPowerControls: Bool) -> [Action] {
        Action.allCases.filter { action in
            action != .typeRemotePassword &&
                action != .copyText &&
                (action != .clean || !fullscreen) &&
                (action != .power || showsPowerControls)
        }
    }
    #endif

    static func mobileWideTrailingActions(connected: Bool, showsPowerControls: Bool) -> [Action] {
        var actions: [Action] = []
        if connected {
            actions.append(.media)
            if showsPowerControls { actions.append(.power) }
            actions.append(.clean)
        }
        actions.append(.settings)
        return actions
    }

    static func mobileCompactOverflowActions(showsPowerControls: Bool) -> [Action] {
        showsPowerControls ? [.media, .power, .clean, .settings] : [.media, .clean, .settings]
    }

    #if os(iOS) || os(visionOS)
    @Environment(KVMDeviceManager.self) private var devices
    @AppStorage(PadTouchMode.preferenceKey) private var padTouchModeRaw = PadTouchMode.defaultMode.rawValue

    private var touchMode: PadTouchMode { PadTouchMode.resolved(padTouchModeRaw) }

    private var touchModeBinding: Binding<PadTouchMode> {
        Binding(
            get: { PadTouchMode.resolved(padTouchModeRaw) },
            set: { padTouchModeRaw = $0.rawValue }
        )
    }

    var body: some View {
        #if os(visionOS)
        let compact = isNarrowVisionLayout || layout == .icons
        HStack(spacing: 4) {
            connectionsButton
            if connected {
                padButton(.keyboard)
                padButton(.nextPinchRightClick)
                if !isNarrowVisionLayout { clipboardMenu }
                padButton(.viewOnly)
                audioButton
            }
            VisionWindowSizeButton(labeled: layout == .labeled)
            if compact {
                compactOverflowMenu
            } else {
                touchModeMenu
                ForEach(Self.mobileWideTrailingActions(connected: connected, showsPowerControls: showsPowerControls), id: \.self) { action in
                    padButton(action)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .fixedSize(horizontal: true, vertical: false)
        #else
        let compact = layout == .minimal || layout == .menu
        HStack(spacing: 0) {
            connectionsButton
            Spacer(minLength: 0)
            if connected {
                padButton(.keyboard)
                clipboardMenu
                padButton(.viewOnly)
                audioButton
            }
            if compact {
                compactOverflowMenu
            } else {
                touchModeMenu
                ForEach(Self.mobileWideTrailingActions(connected: connected, showsPowerControls: showsPowerControls), id: \.self) { action in
                    padButton(action)
                }
            }
        }
        .padding(.vertical, 3)
        #endif
    }

    #if os(visionOS)
    private var isNarrowVisionLayout: Bool { layout == .menu || layout == .minimal }
    #endif

    private var connectionsButton: some View {
        #if os(visionOS)
        let showsName = !isNarrowVisionLayout
        #else
        let showsName = layout != .minimal
        #endif
        return Button { perform(.devices) } label: {
            HStack(spacing: 6) {
                Image(systemName: "display.2")
                if showsName {
                    Text(devices.connectedDevice?.displayName ?? "Connections")
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        #if os(visionOS)
                        .frame(maxWidth: layout == .labeled ? 220 : 140)
                        #endif
                }
                #if os(visionOS)
                if showsName {
                    Image(systemName: "chevron.down").font(.caption.bold())
                }
                #else
                Image(systemName: "chevron.down").font(.caption.bold())
                #endif
            }
            #if os(visionOS)
            .padding(.horizontal, showsName ? 12 : 0)
            #endif
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Capsule())
        }
        #if os(visionOS)
        .buttonStyle(.borderless)
        .popover(isPresented: $showingConnections, arrowEdge: .bottom) {
            connectionsPopoverContent()
                .presentationCompactAdaptation(.popover)
        }
        #else
        .popover(isPresented: $showingConnections, arrowEdge: .top) {
            connectionsPopoverContent()
                .presentationCompactAdaptation(.popover)
        }
        #endif
        .accessibilityLabel("Connections · \(connectionStatus)")
    }

    private var clipboardMenu: some View {
        Menu {
            clipboardCommands
        } label: {
            Image(systemName: selectingText ? "text.viewfinder" : "clipboard")
                .frame(width: 44, height: 44)
        }
        #if os(visionOS)
        .menuStyle(.borderlessButton)
        #endif
        .accessibilityLabel("Clipboard")
        .disabled(!hasEnabledClipboardCommand)
    }

    private var audioButton: some View {
        padButton(.audio)
            #if os(visionOS)
            .popover(isPresented: $showingAudio, arrowEdge: .bottom) {
                audioPopoverContent()
                    .presentationCompactAdaptation(.popover)
            }
            #else
            .popover(isPresented: $showingAudio) {
                audioPopoverContent()
                    .presentationCompactAdaptation(.popover)
            }
            #endif
    }

    private var compactOverflowMenu: some View {
        Menu {
            #if os(visionOS)
            if isNarrowVisionLayout && connected {
                Menu("Clipboard", systemImage: selectingText ? "text.viewfinder" : "clipboard") {
                    clipboardCommands
                }
                .disabled(!hasEnabledClipboardCommand)
                Divider()
            }
            #endif
            touchModeMenuContent
            Divider()
            ForEach(Self.mobileCompactOverflowActions(showsPowerControls: showsPowerControls), id: \.self) { action in
                Button(action.title, systemImage: action.symbol) { perform(action) }
                    .disabled(!enabled(action))
            }
        } label: {
            Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
        }
        #if os(visionOS)
        .menuStyle(.borderlessButton)
        #endif
        .accessibilityLabel("Viewer controls")
    }

    private var touchModeMenu: some View {
        Menu {
            touchModeMenuContent
        } label: {
            Image(systemName: touchMode.symbol)
                .frame(width: 44, height: 44)
        }
        #if os(visionOS)
        .menuStyle(.borderlessButton)
        #endif
        .accessibilityLabel("Touch Input: \(touchMode.title)")
    }

    private var touchModeMenuContent: some View {
        Picker("Touch Input", selection: touchModeBinding) {
            ForEach(PadTouchMode.allCases) { mode in
                Label(mode.title, systemImage: mode.symbol).tag(mode)
            }
        }
    }

    private func padButton(_ action: Action) -> some View {
        let isSelected = selected(action)
        #if os(visionOS)
        let isArmedRightClick = action == .nextPinchRightClick && nextPinchRightClick
        let activeBackground = Color.accentColor.opacity(isArmedRightClick ? 0.30 : 0.24)
        let highlight = isArmedRightClick || (action == .keyboard && isSelected)
        let foreground: Color = highlight ? .accentColor : .primary
        let accessibilityValue = switch action {
        case .keyboard: isSelected ? "Focused" : "Not focused"
        case .nextPinchRightClick: isSelected ? "Armed" : ""
        default: ""
        }
        #else
        let activeBackground = Color.accentColor.opacity(0.24)
        let foreground: Color = .primary
        let accessibilityValue = ""
        #endif
        return Button {
            perform(action)
        } label: {
            Image(systemName: action == .audio && microphoneOn ? "mic.fill" : action.symbol)
                #if os(visionOS)
                .symbolEffect(.pulse, value: action == .keyboard ? keyboardStatus.activity : 0)
                #endif
                .frame(width: 44, height: 44)
                .foregroundStyle(foreground)
                .background(isSelected ? activeBackground : .clear, in: Circle())
                .contentShape(Circle())
        }
        #if os(visionOS)
        .buttonStyle(.borderless)
        #endif
        .accessibilityLabel(action.title)
        .accessibilityValue(accessibilityValue)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .disabled(!enabled(action))
    }
    #else
    var body: some View {
        Group {
            if layout == .menu || layout == .minimal {
                cluster {
                    compactMenu
                        .overlay {
                            ZStack {
                                Color.clear
                                    .popover(isPresented: $showingConnections, arrowEdge: .bottom) {
                                        connectionsPopoverContent()
                                    }
                                Color.clear
                                    .popover(isPresented: $showingAudio, arrowEdge: .bottom) {
                                        audioPopoverContent()
                                    }
                            }
                            .allowsHitTesting(false)
                        }
                }
            } else {
                HStack(spacing: 8) {
                    cluster { control(.devices) }
                    cluster {
                        control(.fit)
                        if !fullscreen {
                            divider
                            control(.clean)
                        }
                        divider
                        clipboardMenu
                        divider
                        control(.viewOnly)
                    }
                    cluster {
                        control(.audio)
                        divider
                        control(.media)
                        if showsPowerControls {
                            divider
                            control(.power)
                        }
                        divider
                        control(.settings)
                    }
                }
            }
        }
        .fixedSize()
    }

    private func cluster<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 2, content: content)
            .padding(2)
            .background(.primary.opacity(0.055), in: Capsule())
            .overlay(Capsule().strokeBorder(.primary.opacity(0.09)).allowsHitTesting(false))
    }

    private var divider: some View {
        Rectangle().fill(.primary.opacity(0.15)).frame(width: 1, height: 12)
    }
    #endif

    private var connectionStatus: String {
        if reconnecting { return "Reconnecting" }
        if connecting { return "Connecting" }
        return connected ? "Connected" : "Disconnected"
    }

    private func enabled(_ action: Action) -> Bool {
        switch action {
        case .devices: true
        #if os(macOS)
        case .fit: canFit
        case .clean: !fullscreen
        #else
        case .keyboard: canCopyScreenText && !viewOnly && !selectingText
        #if os(visionOS)
        case .nextPinchRightClick: canCopyScreenText && !viewOnly && !selectingText
        #endif
        case .clean: connected
        #endif
        case .audio: connected && !connecting
        case .typeClipboard: canTypeClipboard
        case .typeRemotePassword: canTypeRemotePassword
        case .copyText: canCopyScreenText
        case .viewOnly: connected
        case .media: canOpenDeviceTools
        case .power: canOpenDeviceTools && showsPowerControls
        case .settings: !connecting
        }
    }

    private func selected(_ action: Action) -> Bool {
        switch action {
        case .devices: showingConnections
        #if os(visionOS)
        case .keyboard: keyboardStatus.focused
        case .nextPinchRightClick: nextPinchRightClick
        #endif
        case .copyText: selectingText
        case .viewOnly: viewOnly
        case .audio: microphoneOn || showingAudio
        default: false
        }
    }

    #if os(macOS)
    private func hint(_ action: Action) -> String {
        switch action {
        case .devices: "Connections · \(connectionStatus)"
        case .fit: "Fit window to guest resolution"
        case .clean: "Hide window controls. Press ⌃⌘C to restore them."
        case .typeClipboard, .copyText: action.title
        case .typeRemotePassword: "Type saved login password on the remote machine"
        case .viewOnly: viewOnly ? "Resume keyboard and mouse control (⇧⌘M)" : "Pause keyboard and mouse control (⇧⌘M)"
        case .audio: microphoneOn ? "Audio controls · Microphone on" : "Audio controls · Sound and microphone"
        case .media: viewOnly ? "Switch to Control to use Virtual Media" : "Virtual Media · Share files or mount a disk image"
        case .power: viewOnly ? "Switch to Control to use ATX power" : "Open power and restart controls"
        case .settings: "Settings (⌘,)"
        }
    }

    @ViewBuilder
    private func control(_ action: Action) -> some View {
        let button = controlButton(action)
        switch action {
        case .devices:
            button.popover(isPresented: $showingConnections, arrowEdge: .bottom) {
                connectionsPopoverContent()
            }
        case .audio:
            button.popover(isPresented: $showingAudio, arrowEdge: .bottom) {
                audioPopoverContent()
            }
        default:
            button
        }
    }

    private func controlButton(_ action: Action) -> some View {
        let active = selected(action)
        let labeled = layout == .labeled && action != .power && action != .settings
            || layout == .compact && (action == .devices || action == .viewOnly)
        return Button {
            perform(action)
        } label: {
            HStack(spacing: 5) {
                if action == .devices && labeled && (connected || connecting || reconnecting) {
                    Circle().fill(connecting || reconnecting ? Color.orange : .green)
                        .frame(width: 7, height: 7)
                } else {
                    Image(systemName: action == .audio && microphoneOn ? "mic.fill" : action == .viewOnly && active ? "eye.fill" : action.symbol)
                        .font(.system(size: 13, weight: .medium))
                        .frame(width: 16)
                }
                if labeled {
                    Text(action.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    if action == .devices {
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    }
                }
            }
            .padding(.horizontal, labeled ? 9 : 6)
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(ControlStyle(active: active, power: action == .power))
        .disabled(!enabled(action))
        .help(hint(action))
        .accessibilityLabel(action == .devices ? "\(action.title), \(connectionStatus)" : action.title)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    #endif

    @ViewBuilder private var clipboardCommands: some View {
        #if os(visionOS)
        PasteButton(payloadType: String.self) { strings in
            if let text = strings.first { onPaste?(text) }
        }
        .disabled(!canTypeClipboard)
        #else
        clipboardCommand(.typeClipboard, shortcut: shortcuts[.paste])
        #endif
        clipboardCommand(.typeRemotePassword, shortcut: nil)
        clipboardCommand(.copyText, shortcut: shortcuts[.copyScreenText])
    }

    private func clipboardCommand(_ action: Action, shortcut: RemoteKeyboardShortcut?) -> some View {
        let title = action == .copyText && selectingText ? "Cancel Text Selection" : action.title
        let label = shortcut.map { title + "   " + $0.displayString } ?? title
        return Button { perform(action) } label: { Label(label, systemImage: action.symbol) }
            .disabled(!enabled(action))
    }

    private var hasEnabledClipboardCommand: Bool {
        canTypeClipboard || canTypeRemotePassword || canCopyScreenText
    }

    #if os(macOS)
    private var clipboardMenu: some View {
        Menu { clipboardCommands } label: {
            HStack(spacing: 5) {
                Image(systemName: "clipboard").frame(width: 16)
                if layout == .labeled {
                    Text("Clipboard").font(.system(size: 12, weight: .medium))
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
            }
            .padding(.horizontal, layout == .labeled ? 9 : 6)
            .frame(height: 24)
            .foregroundStyle(selectingText ? Color.accentColor : .primary)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .disabled(!hasEnabledClipboardCommand)
        .help("Type Mac clipboard text, login password, or copy text from the remote screen")
        .accessibilityLabel("Clipboard")
    }

    // At very small window sizes keep every command reachable without clipping the title bar.
    private var compactMenu: some View {
        Menu {
            ForEach(Self.macOSCompactMenuActions(fullscreen: fullscreen, showsPowerControls: showsPowerControls), id: \.self) { action in
                if action == .typeClipboard {
                    Divider()
                    Menu { clipboardCommands } label: { Label("Clipboard", systemImage: "clipboard") }
                        .disabled(!hasEnabledClipboardCommand)
                } else {
                    if action == .fit || action == .media || action == .power { Divider() }
                    Button {
                        perform(action)
                    } label: {
                        Label(action.title, systemImage: selected(action) ? "checkmark" : action.symbol)
                    }
                    .disabled(!enabled(action))
                }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "ellipsis.circle").font(.system(size: 14, weight: .medium))
                if layout == .menu {
                    Text("Controls").font(.system(size: 12, weight: .medium))
                }
            }
            .padding(.horizontal, layout == .menu ? 9 : 6)
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(minWidth: layout == .menu ? 88 : 28, minHeight: 24)
        .help("Viewer controls")
        .accessibilityLabel("Viewer controls")
    }

    private struct ControlStyle: ButtonStyle {
        let active: Bool
        let power: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hovered = false

        func makeBody(configuration: Configuration) -> some View {
            let highlight = hovered && enabled
            let tint = power && highlight ? Color.red : Color.primary
            configuration.label
                .foregroundStyle(active ? Color.white : tint)
                .background {
                    Capsule().fill(active ? Color.accentColor : tint.opacity(highlight ? 0.1 : 0))
                    if configuration.isPressed { Capsule().fill(.black.opacity(0.15)) }
                }
                .opacity(enabled ? 1 : 0.38)
                .onHover { hovered = $0 }
        }
    }
    #endif
}

struct QuickAudioPanel: View {
    var manager: WebRTCManager
    let device: KVMDevice

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeading(
                title: "Audio",
                symbol: "speaker.wave.2.fill",
                detail: device.displayName,
                size: .compact,
                showsDivider: true
            )
            ConnectionAudioToggle(title: "Play remote sound", manager: manager, device: device, microphone: false)
            PlaybackVolumeControl(manager: manager, device: device)
            Divider()
            ConnectionAudioToggle(title: "Share microphone", manager: manager, device: device, microphone: true)
            Text("These settings are remembered for \(device.displayName).")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let notice = manager.audioNotice {
                Text(notice).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if manager.updatingAudio {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Updating audio…").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        .toggleStyle(.switch).padding(20)
        #if os(macOS)
        .frame(width: 356)
        #else
        .frame(minWidth: 300, idealWidth: 340, maxWidth: 380)
        #endif
    }

}

struct ConnectionAudioToggle: View {
    let title: String
    var manager: WebRTCManager
    let device: KVMDevice?
    let microphone: Bool

    var body: some View {
        Toggle(title, isOn: Binding(get: {
            let preferences = manager.audioPreferences(for: device)
            return microphone ? preferences.microphone : preferences.playback
        }, set: { enabled in Task { await manager.setAudio(microphone: microphone, enabled: enabled, for: device) } }))
        .disabled(manager.updatingAudio || manager.isConnecting)
    }
}

struct PlaybackVolumeControl: View {
    var manager: WebRTCManager
    let device: KVMDevice?

    var body: some View {
        let preferences = manager.audioPreferences(for: device)
        HStack {
            Image(systemName: "speaker.fill").accessibilityHidden(true)
            Slider(value: Binding(get: { manager.audioPreferences(for: device).volume }, set: { manager.setPlaybackVolume($0, for: device) }),
                   in: 0...1)
                .accessibilityLabel("Remote playback volume")
            Text(preferences.volume.formatted(.percent)).monospacedDigit().frame(minWidth: 42, alignment: .trailing)
        }
        .disabled(!preferences.playback)
    }
}
