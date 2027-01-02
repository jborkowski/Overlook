import SwiftUI
import OverlookDevice
import OverlookFoundation
import OverlookInput

enum ViewerShortcutBarVisibility {
    static func showsNoVideoSignalOverlay(
        isNoVideoSignal: Bool,
        isStreamPausedForBackground: Bool,
        isGLKVMWebSocketLost: Bool,
        signalingLost: Bool,
        webRTCConnected: Bool
    ) -> Bool {
        isNoVideoSignal && !isStreamPausedForBackground &&
            !isGLKVMWebSocketLost && !signalingLost && webRTCConnected
    }

    static func showsRecoveryOverlay(
        isNoVideoSignal: Bool,
        isStreamPausedForBackground: Bool,
        isGLKVMWebSocketLost: Bool,
        signalingLost: Bool,
        webRTCConnected: Bool,
        hasEverConnectedToStream: Bool,
        isStreamStalled: Bool,
        isConnecting: Bool,
        recoveryMessage: String?
    ) -> Bool {
        let noSignal = showsNoVideoSignalOverlay(
            isNoVideoSignal: isNoVideoSignal,
            isStreamPausedForBackground: isStreamPausedForBackground,
            isGLKVMWebSocketLost: isGLKVMWebSocketLost,
            signalingLost: signalingLost,
            webRTCConnected: webRTCConnected
        )
        return noSignal || recoveryMessage != nil || isConnecting || isStreamStalled ||
            (hasEverConnectedToStream && !webRTCConnected) || isGLKVMWebSocketLost
    }

    static func showsBar(
        isConnected: Bool,
        isCleanView: Bool,
        isOCRModeEnabled: Bool,
        showsRecoveryOverlay: Bool,
        isStreamPausedForBackground: Bool,
        showsShortcutBar: Bool
    ) -> Bool {
        isConnected && !isCleanView && !isOCRModeEnabled &&
            !showsRecoveryOverlay && !isStreamPausedForBackground && showsShortcutBar
    }

    static func showsReleaseEscapeHatch(
        isConnected: Bool,
        isOCRModeEnabled: Bool,
        showsRecoveryOverlay: Bool,
        isStreamPausedForBackground: Bool,
        showsShortcutBar: Bool,
        isViewOnly: Bool,
        usesExclusiveKeyboard: Bool,
        hasExclusiveControl: Bool
    ) -> Bool {
        isConnected && !showsShortcutBar && usesExclusiveKeyboard && hasExclusiveControl &&
            !isViewOnly && !isOCRModeEnabled && !showsRecoveryOverlay && !isStreamPausedForBackground
    }
}

enum ViewerShortcutBarLayout {
    static let narrowWidthThreshold: CGFloat = 560

    static func isNarrow(availableWidth: CGFloat) -> Bool {
        availableWidth < narrowWidthThreshold
    }

    static func inlineQuickPresets(availableWidth: CGFloat) -> [RemoteShortcutPreset] {
        if isNarrow(availableWidth: availableWidth) {
            return [ViewerShortcutCatalog.escape, ViewerShortcutCatalog.ctrlAltDelete]
        }
        return ViewerShortcutCatalog.quickPresets
    }

    static func menuQuickPresets(availableWidth: CGFloat) -> [RemoteShortcutPreset] {
        if isNarrow(availableWidth: availableWidth) {
            return [ViewerShortcutCatalog.altTab, ViewerShortcutCatalog.ctrlShiftEscape]
        }
        return []
    }

    static func deviceShortcutPresets(from shortcuts: [GLKVMSystemConfigShortcut]) -> [RemoteShortcutPreset] {
        ViewerShortcutCatalog.uniqueDeviceShortcuts(from: shortcuts.map { ($0.label, $0.keys) })
    }

    static let mobileShortcutsMenuPresets: [RemoteShortcutPreset] = [
        ViewerShortcutCatalog.altTab,
        ViewerShortcutCatalog.altF4,
        ViewerShortcutCatalog.ctrlShiftEscape,
        ViewerShortcutCatalog.winKey,
        ViewerShortcutCatalog.winLock,
        ViewerShortcutCatalog.winDisplay,
        ViewerShortcutCatalog.altShift,
    ]
}

#if os(macOS)
struct ViewerShortcutBar: View {
    @Environment(InputManager.self) private var inputManager
    @Environment(PowerProfile.self) private var powerProfile

    let availableWidth: CGFloat
    let isViewOnly: Bool

    @State private var isCollapsed: Bool

    init(availableWidth: CGFloat, isViewOnly: Bool, initiallyCollapsed: Bool = false) {
        self.availableWidth = availableWidth
        self.isViewOnly = isViewOnly
        self._isCollapsed = State(initialValue: initiallyCollapsed)
    }

    private var inlinePresets: [RemoteShortcutPreset] {
        ViewerShortcutBarLayout.inlineQuickPresets(availableWidth: availableWidth)
    }

    private var overflowQuickPresets: [RemoteShortcutPreset] {
        ViewerShortcutBarLayout.menuQuickPresets(availableWidth: availableWidth)
    }

    private var devicePresets: [RemoteShortcutPreset] {
        ViewerShortcutBarLayout.deviceShortcutPresets(from: inputManager.deviceShortcuts)
    }

    private var showsCaptureStatus: Bool {
        inputManager.usesExclusiveKeyboard && !isViewOnly
    }

    var body: some View {
        Group {
            if isCollapsed {
                collapsedPill
            } else {
                expandedBar
            }
        }
        .padding(4)
        .background(powerProfile.overlaySurface(.regularMaterial), in: Capsule())
        .overlay(Capsule().strokeBorder(.primary.opacity(0.12)).allowsHitTesting(false))
        .shadow(color: .black.opacity(0.16), radius: 8, y: 2)
    }

    private var expandedBar: some View {
        HStack(spacing: 3) {
            ForEach(inlinePresets) { preset in
                shortcutButton(preset)
            }

            keysMenu

            if showsCaptureStatus {
                barDivider
                captureStatusControl
            }

            barDivider

            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isCollapsed = true
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
                    .frame(width: 22, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(ShortcutPillButtonStyle())
            .accessibilityLabel("Collapse shortcut bar")
            .help("Minimize shortcut bar")
        }
    }

    private var collapsedPill: some View {
        HStack(spacing: 3) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isCollapsed = false
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "keyboard")
                        .font(.system(size: 11, weight: .medium))
                    if !showsCaptureStatus || !inputManager.hasExclusiveControl {
                        Text("Shortcuts")
                            .font(.system(size: 11, weight: .medium))
                    }
                    Image(systemName: "chevron.up")
                        .font(.system(size: 9, weight: .semibold))
                }
                .padding(.horizontal, 8)
                .frame(height: 24)
                .contentShape(Capsule())
            }
            .buttonStyle(ShortcutPillButtonStyle())
            .accessibilityLabel("Expand shortcut bar")
            .help("Show shortcut bar")

            if showsCaptureStatus && inputManager.hasExclusiveControl {
                barDivider
                captureStatusControl
            }
        }
    }

    private func shortcutButton(_ preset: RemoteShortcutPreset) -> some View {
        Button {
            inputManager.sendRemoteKeyChord(preset.keys)
        } label: {
            Text(preset.shortTitle)
                .font(.system(size: 11, weight: .medium))
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .contentShape(Capsule())
        }
        .buttonStyle(ShortcutPillButtonStyle())
        .disabled(!inputManager.canSendKeyChord(preset.keys))
        .accessibilityLabel(preset.title)
        .help("Send \(preset.title) to remote")
    }

    private var keysMenu: some View {
        Menu {
            if !overflowQuickPresets.isEmpty {
                Section("Quick Shortcuts") {
                    ForEach(overflowQuickPresets) { preset in
                        menuItem(preset)
                    }
                }
                Divider()
            }

            Section("System & Window") {
                ForEach(ViewerShortcutCatalog.systemPresets) { preset in
                    menuItem(preset)
                }
            }

            Divider()

            Section("Missing Keys") {
                ForEach(ViewerShortcutCatalog.missingKeyPresets) { preset in
                    menuItem(preset)
                }
            }

            Divider()

            Section("Navigation") {
                ForEach(ViewerShortcutCatalog.navigationPresets) { preset in
                    menuItem(preset)
                }
            }

            Divider()

            Menu("F1–F12") {
                ForEach(ViewerShortcutCatalog.functionPresets) { preset in
                    menuItem(preset)
                }
            }

            if !devicePresets.isEmpty {
                Divider()
                Section("Device Shortcuts") {
                    ForEach(devicePresets) { preset in
                        menuItem(preset)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text("Keys")
                    .font(.system(size: 11, weight: .medium))
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .contentShape(Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Keys")
        .help("Send system, navigation, function, or KVM shortcuts")
    }

    private func menuItem(_ preset: RemoteShortcutPreset) -> some View {
        Button(preset.title) {
            inputManager.sendRemoteKeyChord(preset.keys)
        }
        .disabled(!inputManager.canSendKeyChord(preset.keys))
    }

    @ViewBuilder
    private var captureStatusControl: some View {
        if inputManager.hasExclusiveControl {
            Button {
                inputManager.releaseExclusiveControl()
            } label: {
                Label("Release \(inputManager.releaseKey.label)", systemImage: "keyboard.chevron.compact.down")
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .contentShape(Capsule())
            }
            .buttonStyle(ShortcutPillButtonStyle())
            .accessibilityLabel("Release control with \(inputManager.releaseKey.keyNames)")
            .help("Return the keyboard and mouse to this Mac (\(inputManager.releaseKey.keyNames))")
        } else {
            Label("Click video · \(inputManager.releaseKey.label)", systemImage: "keyboard")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .accessibilityLabel("Click the video to take control. Press \(inputManager.releaseKey.keyNames) to return to this Mac.")
                .allowsHitTesting(false)
        }
    }

    private var barDivider: some View {
        Rectangle()
            .fill(.primary.opacity(0.15))
            .frame(width: 1, height: 14)
    }
}

struct ViewerShortcutReleasePill: View {
    @Environment(InputManager.self) private var inputManager
    @Environment(PowerProfile.self) private var powerProfile

    var body: some View {
        Button {
            inputManager.releaseExclusiveControl()
        } label: {
            Label("Release \(inputManager.releaseKey.label)", systemImage: "keyboard.chevron.compact.down")
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(powerProfile.overlaySurface(.regularMaterial), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Release control with \(inputManager.releaseKey.keyNames)")
        .help("Return the keyboard and mouse to this Mac (\(inputManager.releaseKey.keyNames))")
    }
}

private struct ShortcutPillButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color.primary)
            .background {
                if configuration.isPressed {
                    Capsule().fill(.primary.opacity(0.16))
                } else if hovered && enabled {
                    Capsule().fill(.primary.opacity(0.10))
                }
            }
            .opacity(enabled ? 1 : 0.38)
            .onHover { hovered = $0 }
    }
}
#endif
