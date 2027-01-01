import SwiftUI
import Foundation
import AppKit

struct ContentView: View {
    @Environment(WebRTCManager.self) var webRTCManager
    @Environment(InputManager.self) var inputManager
    @Environment(OCRManager.self) var ocrManager
    @Environment(SessionRecovery.self) var sessionRecovery
    @Environment(KVMDeviceManager.self) var kvmDeviceManager
    @Environment(PowerProfile.self) var powerProfile
    
    @State private var deviceChoice: KVMDevice?
    private var selectedDevice: KVMDevice? {
        KVMDevice.selection(in: kvmDeviceManager.availableDevices, preferring: deviceChoice)
    }

    @State private var isConnected = false
    private var isConnecting: Bool { kvmDeviceManager.isStartingConnection }
    @State private var isOCRModeEnabled = false
    @State private var isCleanView = false
    @State private var isShowingOCRResult = false
    @State private var showingSettings = false
    @State private var settingsPage: SettingsPage = .keyboard
    @State private var showingAudio = false
    @State private var powerControls: ATXPower?
    @State private var mediaLibrary: MediaLibrary?
    @State private var selectedText = ""

    @State private var savingDeviceOnly = false
    @State private var savedDeviceAddress: String?
    @State private var showingManualConnect = false
    @State private var manualHostPort = ""
    @State private var manualPort = "443"

    @State private var manualPassword = ""

    @State private var passwordPrompt: PasswordPrompt?
    @State private var pendingPassword = ""
    @State private var pendingTwoFactorCode = ""
    @State private var pendingRememberPassword = false
    @State private var connectionErrorMessage: String?
    @State private var pendingCertificateChange: PendingCertificateChange?

    @State private var isReconnecting = false

    @State private var showingConnections = false
    @State private var didAutoOpenConnections = false

    @State private var pausedCaptureKeyboardWasEnabled: Bool?
    @State private var pausedCaptureMouseWasEnabled: Bool?
    @State private var isInputCapturePausedForUI: Bool = false

    @State private var windowRef: NSWindow?

    @State private var isFullscreen: Bool = false
    @State private var isSystemSleeping: Bool = false
    @State private var isWindowMiniaturized: Bool = false
    @State private var isAppHidden: Bool = false
    @State private var isVideoRenderingPaused: Bool = false
    @State private var backgroundPauseTask: Task<Void, Never>?
    private static let backgroundStreamPauseDelay: Duration = .seconds(30)
    @State private var toolbarLayout: ContentControlBar.Layout = .minimal
    @State private var showFullscreenControls: Bool = false
    @State private var fullscreenHoverTask: Task<Void, Never>?

    @State private var windowSizeController = WindowSizeController()

    @AppStorage("overlook.appAppearance") private var appAppearance: String = "system"

    private var preferredColorScheme: ColorScheme? {
        switch appAppearance {
        case "light":
            return .light
        case "dark":
            return .dark
        default:
            return nil
        }
    }

    private var windowTitle: String {
        guard let device = kvmDeviceManager.connectedDevice, isConnected else { return "Overlook" }
        return "Overlook – \(device.displayName)"
    }

    private func applyAppAppearance() {
        switch appAppearance {
        case "light":
            NSApp.appearance = NSAppearance(named: .aqua)
        case "dark":
            NSApp.appearance = NSAppearance(named: .darkAqua)
        default:
            NSApp.appearance = nil
        }
    }
    
    var body: some View {
        sessionPresentations(sessionCommands(sessionEvents(sessionContent)))
    }

    private var sessionContent: some View {
        ZStack(alignment: .trailing) {
            VideoSurfaceView(
                isOCRModeEnabled: $isOCRModeEnabled,
                selectedText: $selectedText,
                isShowingOCRResult: $isShowingOCRResult,
                isReconnecting: isReconnecting || sessionRecovery.phase == .attempting,
                recoveryMessage: sessionRecovery.phase.message,
                isViewOnly: isViewOnly,
                onReconnect: {
                    reconnectToConnectedDevice()
                }
            )
            // Covers the hidden title bar in clean view. Without clean view the content
            // starts below the toolbar, so there is no safe area to ignore.
            .ignoresSafeArea()
            .allowsHitTesting(!showingSettings && !showingConnections)

            if isFullscreen && !showingSettings && !showingConnections {
                fullscreenToolbar
            }

            if !isConnected && !webRTCManager.isConnecting && webRTCManager.connectFailureMessage == nil {
                Rectangle().fill(Color(nsColor: .underPageBackgroundColor).gradient).ignoresSafeArea()
                if !showingConnections {
                    VStack(spacing: 14) {
                        Image(systemName: "display.2").font(.system(size: 42)).foregroundStyle(.secondary)
                        Text("Overlook").font(.title.bold())
                        Button("Show Connections") { showingConnections = true }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }

            PasteProgressIndicator(isCleanView: isCleanView)

            if showingConnections {
                if isConnected {
                    Color.black.opacity(0.18)
                        .ignoresSafeArea()
                        .onTapGesture { showingConnections = false }
                }
                ConnectionsPopoverView(
                    selectedDevice: Binding(get: { selectedDevice }, set: { deviceChoice = $0 }),
                    isConnected: isConnected,
                    isScanning: kvmDeviceManager.isScanning,
                    devices: kvmDeviceManager.availableDevices,
                    connectedDevice: kvmDeviceManager.connectedDevice,
                    selectedDeviceHasSavedPassword: selectedDevice.map { kvmDeviceManager.hasSavedPassword(for: $0) } ?? false,
                    isRenderingPaused: isVideoRenderingPaused,
                    onScan: {
                        kvmDeviceManager.scanForDevices()
                    },
                    savedDeviceAddress: savedDeviceAddress,
                    onAddDevice: { presentDeviceForm(savingOnly: true) },
                    onToggleConnection: {
                        toggleConnection()
                    },
                    onForgetSelectedDevice: forgetSelectedDevice,
                    onForgetSelectedPassword: { device in
                        kvmDeviceManager.forgetSavedPassword(for: device)
                    },
                    isConnecting: isConnecting,
                    onClose: { showingConnections = false }
                )
                .frame(maxWidth: 404)
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: isConnected ? .topLeading : .center)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: showingConnections)
        .onGeometryChange(for: ContentControlBar.Layout.self) { geometry in
            ContentControlBar.Layout(width: geometry.size.width)
        } action: { layout in
            toolbarLayout = layout
        }
        .background(WindowAspectRatioSetter(videoSize: webRTCManager.videoSize, isCleanView: $isCleanView))
        .background(WindowTitleSetter(title: windowTitle, isCleanView: isCleanView,
                                      compactTitle: toolbarLayout == .minimal, isFullscreen: isFullscreen))
        .background(WindowObserver(reportInitial: true) { window in
            guard let window, windowRef !== window else { return }
            DispatchQueue.main.async {
                windowRef = window
            }
        })
        .focusedSceneValue(\.cleanView, focusedCleanViewBinding)
        .focusedSceneValue(\.viewOnlyMode, focusedViewOnlyBinding)
        .preferredColorScheme(preferredColorScheme)
    }

    private func sessionEvents(_ content: some View) -> some View {
        windowEvents(content)
        .onAppear {
            applyAppAppearance()
            inputManager.setup(with: webRTCManager)
            inputManager.setGLKVMClient(kvmDeviceManager.glkvmClient)

            updateInputCaptureForUIOverlays()

            if !didAutoOpenConnections, !isConnected {
                didAutoOpenConnections = true
                if handleOpenRequest() {
                    return
                }
                showingConnections = true
                if let device = kvmDeviceManager.takeStartupDevice() {
                    deviceChoice = device
                    connectToDevice(device)
                }
            } else {
                handleOpenRequest()
            }
            handleDisconnectRequest()
        }
        .onChange(of: recoverySignal, initial: true) { _, signal in
            if signal.interrupted { inputManager.releaseExclusiveControl(preservingPaste: true) }
            let client = kvmDeviceManager.glkvmClient
            let device = kvmDeviceManager.connectedDevice
            sessionRecovery.update(signal) { await recoverSession(device: device, client: client) }
        }
        .onChange(of: showingAudio) { _, _ in updateInputCaptureForUIOverlays() }
        .onChange(of: isOCRModeEnabled) { _, _ in
            updateInputCaptureForUIOverlays()
            updateVideoRenderingPause()
        }
        .onChange(of: kvmDeviceManager.connectedDevice?.id) { _, _ in showingAudio = false }
        .onChange(of: kvmDeviceManager.connectedDevice ?? selectedDevice) { _, target in
            webRTCManager.selectAudioDevice(target)
        }
        .onChange(of: showingSettings) { _, _ in
            updateInputCaptureForUIOverlays()
        }
        .onChange(of: showingConnections) { _, _ in
            updateInputCaptureForUIOverlays()
        }
        .onChange(of: showingManualConnect || passwordPrompt != nil || isShowingOCRResult) { _, _ in
            updateInputCaptureForUIOverlays()
        }
        .onChange(of: mediaLibrary?.id) { _, _ in
            updateInputCaptureForUIOverlays()
        }
        .onChange(of: mediaLibrary?.active) { _, active in
            if active == false {
                mediaLibrary?.close()
                mediaLibrary = nil
            }
        }
        .onChange(of: powerControls?.id) { _, _ in
            updateInputCaptureForUIOverlays()
        }
        .onChange(of: powerControls?.active) { _, active in
            if active == false { powerControls = nil }
        }
        .onChange(of: inputManager.usesExclusiveKeyboard) { _, exclusive in
            if !exclusive && isConnected && !isViewOnly {
                isInputCapturePausedForUI = true
                pausedCaptureKeyboardWasEnabled = true
                pausedCaptureMouseWasEnabled = true
            }
            updateInputCaptureForUIOverlays()
        }
        .onChange(of: inputManager.pasteErrorMessage) { _, _ in
            updateInputCaptureForUIOverlays()
        }
    }

    private func windowEvents(_ content: some View) -> some View {
        content
        .onChange(of: windowRef) { _, newValue in
            isFullscreen = newValue?.styleMask.contains(.fullScreen) ?? false
            isWindowMiniaturized = newValue?.isMiniaturized ?? false
            isAppHidden = NSApp.isHidden
            showFullscreenControls = false
            updateVideoRenderingPause()
        }
        .onChange(of: isConnected) { _, connected in
            updateVideoRenderingPause()
            if connected {
                syncKVMStreamerThrottle(powerProfile.shouldThrottleKVM)
            }
        }
        .onDisappear {
            backgroundPauseTask?.cancel()
            backgroundPauseTask = nil
            powerProfile.setActiveStream(false)
            webRTCManager.setStatsPollingEnabled(false)
            isVideoRenderingPaused = false
            webRTCManager.setVideoRenderingPaused(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            guard isEventForCurrentWindow(note) else { return }
            updateVideoRenderingPause()
            reconcileSessionOnResume()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            updateVideoRenderingPause()
            reconcileSessionOnResume()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { note in
            guard isEventForCurrentWindow(note) else { return }
            isFullscreen = true
            showFullscreenControls = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { note in
            guard isEventForCurrentWindow(note) else { return }
            isFullscreen = false
            showFullscreenControls = false
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { note in
            guard isEventForCurrentWindow(note) else { return }
            updateVideoRenderingPause()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { note in
            guard isEventForCurrentWindow(note) else { return }
            isWindowMiniaturized = true
            updateVideoRenderingPause()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification)) { note in
            guard isEventForCurrentWindow(note) else { return }
            isWindowMiniaturized = false
            updateVideoRenderingPause()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in
            isAppHidden = true
            updateVideoRenderingPause()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)) { _ in
            isAppHidden = false
            updateVideoRenderingPause()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)) { _ in
            isSystemSleeping = true
            updateVideoRenderingPause()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            isSystemSleeping = false
            updateVideoRenderingPause()
            reconcileSessionOnResume()
        }
        .onChange(of: kvmDeviceManager.glkvmClient.map(ObjectIdentifier.init), initial: true) { _, _ in
            inputManager.setGLKVMClient(kvmDeviceManager.glkvmClient)
        }
        .background(WindowSizeControllerAttacher(controller: windowSizeController))
        .focusedSceneValue(windowSizeController)
        .onChange(of: webRTCManager.videoSize, initial: true) { _, size in
            windowSizeController.setVideoSize(size)
        }
    }

    private func isEventForCurrentWindow(_ note: Notification) -> Bool {
        guard let window = note.object as? NSWindow else { return false }
        return windowRef === window
    }

    private func updateVideoRenderingPause() {
        let occluded = windowRef.map { !$0.occlusionState.contains(.visible) } ?? false
        let shouldPause = !isOCRModeEnabled && (isSystemSleeping || isAppHidden || isWindowMiniaturized || occluded)
        if isVideoRenderingPaused != shouldPause {
            isVideoRenderingPaused = shouldPause
        }
        webRTCManager.setVideoRenderingPaused(shouldPause)
        powerProfile.setActiveStream(isConnected && !shouldPause)

        if isConnected && shouldPause {
            if !webRTCManager.isStreamPausedForBackground && backgroundPauseTask == nil {
                backgroundPauseTask = Task { @MainActor in
                    try? await Task.sleep(for: Self.backgroundStreamPauseDelay, tolerance: .seconds(5))
                    guard !Task.isCancelled, isConnected, isVideoRenderingPaused, !webRTCManager.isStreamPausedForBackground else { return }
                    backgroundPauseTask = nil
                    await pauseStreamForBackground()
                }
            }
        } else {
            backgroundPauseTask?.cancel()
            backgroundPauseTask = nil
            if isConnected && !shouldPause && webRTCManager.isStreamPausedForBackground {
                Task { @MainActor in
                    await resumeStreamFromBackground()
                }
            }
        }
    }

    private func pauseStreamForBackground() async {
        await webRTCManager.pauseStreamForBackground()
        await inputManager.setStreamRequested(false)
    }

    private func resumeStreamFromBackground() async {
        guard isConnected, !isConnecting, !isReconnecting, let device = kvmDeviceManager.connectedDevice else { return }
        if let client = kvmDeviceManager.glkvmClient, await isSessionRejected(by: client) {
            connectToDevice(device)
            return
        }
        await inputManager.setStreamRequested(true)
        let turn = try? await kvmDeviceManager.glkvmClient?.getTurnCredentials()
        guard isConnected, kvmDeviceManager.connectedDevice?.id == device.id else { return }
        await webRTCManager.resumeStreamFromBackground(turnCredentials: turn)
    }

    private func reconcileSessionOnResume() {
        guard isConnected, !isConnecting, !isReconnecting, !isVideoRenderingPaused else { return }
        if webRTCManager.isStreamPausedForBackground {
            Task { @MainActor in
                await resumeStreamFromBackground()
            }
            return
        }
        if webRTCManager.signalingLost || webRTCManager.isStreamStalled || inputManager.isGLKVMWebSocketLost || (!webRTCManager.isConnected && !webRTCManager.isConnecting) {
            reconnectToConnectedDevice()
        }
    }

    private func syncKVMStreamerThrottle(_ shouldThrottle: Bool) {
        guard let client = kvmDeviceManager.glkvmClient else { return }
        if shouldThrottle {
            Task {
                await powerProfile.applyKVMThrottleIfNeeded(
                    readState: {
                        let state = try await client.getStreamerState()
                        return PowerProfile.StreamerThrottleSnapshot(
                            desiredFps: state.params?.desiredFps ?? 60,
                            h264Bitrate: state.params?.h264Bitrate ?? 2000
                        )
                    },
                    applyParams: { try await client.setStreamerParams($0) }
                )
            }
        } else {
            Task {
                await powerProfile.restoreKVMThrottleIfNeeded { try await client.setStreamerParams($0) }
            }
        }
    }

    private func powerProfileSync(_ content: some View) -> some View {
        content
        .onChange(of: powerProfile.statsPollInterval, initial: true) { _, interval in
            webRTCManager.setStatsPollInterval(interval)
        }
        .onChange(of: powerProfile.prefersLowPowerMouseRate, initial: true) { _, lowPower in
            inputManager.setMouseMoveRate(lowPower: lowPower)
        }
        .onChange(of: powerProfile.shouldThrottleKVM, initial: true) { _, shouldThrottle in
            syncKVMStreamerThrottle(shouldThrottle)
        }
    }

    private func sessionCommands(_ content: some View) -> some View {
        powerProfileSync(content)
        .onChange(of: kvmDeviceManager.openRequest?.id) { _, _ in
            handleOpenRequest()
        }
        .onChange(of: kvmDeviceManager.disconnectRequest?.id) { _, _ in
            handleDisconnectRequest()
        }
        .onChange(of: kvmDeviceManager.connectedDevice?.id, initial: true) { _, _ in
            if let device = kvmDeviceManager.connectedDevice {
                deviceChoice = device
                isConnected = true
                showingConnections = false
            } else {
                if isConnected { showingConnections = true }
                isConnected = false
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .overlookOpenSettings)) { _ in
            guard windowRef?.isKeyWindow == true else { return }
            openSettings()
        }
        .onReceive(NotificationCenter.default.publisher(for: .overlookSelectTextToCopy)) { note in
            guard let window = note.object as? NSWindow, windowRef === window, canSelectScreenText else { return }
            isOCRModeEnabled = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .overlookToggleCleanView)) { note in
            toggleCleanViewFromShortcut(note)
        }
        .onChange(of: appAppearance) { _, _ in
            applyAppAppearance()
        }
    }

    private func sessionPresentations(_ content: some View) -> some View {
        content
        .sheet(isPresented: $showingAudio) {
            if let device = kvmDeviceManager.connectedDevice {
                QuickAudioPanel(manager: webRTCManager, device: device)
            }
        }
        .sheet(isPresented: $showingSettings) {
            WebUISettingsPanel(
                isPresented: $showingSettings,
                page: $settingsPage,
                settingsDevice: kvmDeviceManager.connectedDevice ?? selectedDevice,
                selectedDevice: Binding(get: { selectedDevice }, set: { deviceChoice = $0 }),
                isConnected: isConnected,
                isConnecting: isConnecting,
                isRenderingPaused: isVideoRenderingPaused,
                savedDeviceAddress: savedDeviceAddress,
                onConnect: { device in connectToDevice(device) },
                onDisconnect: { endSession(showConnectionsOverlay: false) },
                onSaveManualDevice: { address, customName in
                    let device = kvmDeviceManager.saveManualDevice(host: address.host, port: address.port, customName: customName)
                    savedDeviceAddress = device.connectionString
                    deviceChoice = device
                },
                onForgetDevice: forgetSelectedDevice
            )
        }
        .sheet(item: $mediaLibrary) { library in
            VirtualMediaPanel(library: library)
        }
        .sheet(item: $powerControls) { control in
            ATXPowerSheet(control: control)
        }
        .sheet(isPresented: $isShowingOCRResult, onDismiss: {
            isOCRModeEnabled = false
        }) {
            OCRResultView(selectedText: $selectedText)
        }
        .sheet(isPresented: $showingManualConnect) {
            ManualConnectSheet(
                isPresented: $showingManualConnect,
                hostPort: $manualHostPort,
                port: $manualPort,
                password: $manualPassword,
                savingOnly: savingDeviceOnly,
                onConnect: manualConnect
            )
        }
        .sheet(item: $passwordPrompt) { prompt in
            PasswordPromptSheet(
                password: $pendingPassword,
                twoFactorCode: $pendingTwoFactorCode,
                rememberPassword: $pendingRememberPassword,
                needsTwoFactorCode: prompt.needsTwoFactorCode,
                message: prompt.message,
                onCancel: {
                    passwordPrompt = nil
                    pendingPassword = ""
                    pendingTwoFactorCode = ""
                },
                onConnect: {
                    connectToDevice(prompt.device, password: pendingPassword, twoFactorCode: pendingTwoFactorCode, rememberPassword: pendingRememberPassword)
                    passwordPrompt = nil
                    pendingPassword = ""
                    pendingTwoFactorCode = ""
                }
            )
        }
        .alert(
            "Keyboard capture unavailable",
            isPresented: Binding(
                get: { inputManager.keyboardCaptureError != nil },
                set: { if !$0 { inputManager.keyboardCaptureError = nil } }
            )
        ) {
            Button("Open Accessibility Settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                    NSWorkspace.shared.open(url)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(inputManager.keyboardCaptureError ?? "")
        }
        .alert(
            "Paste Failed",
            isPresented: Binding(
                get: { inputManager.pasteErrorMessage != nil },
                set: { if !$0 { inputManager.pasteErrorMessage = nil } }
            )
        ) {
            Button("OK") {
                inputManager.pasteErrorMessage = nil
            }
        } message: {
            Text(inputManager.pasteErrorMessage ?? "")
        }
        .alert(
            "Connection Failed",
            isPresented: Binding(
                get: { connectionErrorMessage != nil },
                set: { if !$0 { connectionErrorMessage = nil } }
            )
        ) {
            Button("OK") {
                connectionErrorMessage = nil
            }
        } message: {
            Text(connectionErrorMessage ?? "")
        }
        .modifier(CertificateChangeAlert(change: $pendingCertificateChange) { change in
            kvmDeviceManager.trustNewCertificate(change.mismatch)
            connectToDevice(change.device, password: change.password, twoFactorCode: change.twoFactorCode, rememberPassword: change.rememberPassword)
        })
        .toolbar {
            windowToolbar
        }
    }

    @ToolbarContentBuilder
    private var windowToolbar: some ToolbarContent {
        if !isFullscreen {
            // AppKit can leave the old, wider item in overflow until the next resize.
            // Recreate it only when crossing a layout breakpoint.
            ToolbarItem(id: "viewer.\(toolbarLayout.rawValue)", placement: .automatic) { viewerToolbar }
                .sharedBackgroundVisibility(.hidden)
        }
    }

    private var viewerToolbar: some View {
        let client = kvmDeviceManager.glkvmClient
        return ContentControlBar(
            layout: toolbarLayout, fullscreen: isFullscreen,
            connected: isConnected, connecting: isConnecting, reconnecting: isReconnecting || sessionRecovery.phase == .attempting,
            devicesOpen: showingConnections, canFit: webRTCManager.videoSize != nil,
            selectingText: isOCRModeEnabled, viewOnly: isViewOnly,
            canTypeClipboard: canSelectScreenText && !isOCRModeEnabled && inputManager.canTypeMacClipboard,
            canCopyScreenText: canSelectScreenText,
            shortcuts: inputManager.remoteKeyboardShortcuts,
            microphoneOn: webRTCManager.micEnabled,
            canOpenDeviceTools: kvmDeviceManager.connectedDevice != nil && kvmDeviceManager.glkvmClient != nil
                && !isReconnecting && !isViewOnly && !showingSettings && !showingConnections
        ) { action in
            switch action {
            case .devices: showingConnections.toggle()
            case .fit: fitWindowToGuest()
            case .clean: isCleanView = true
            case .typeClipboard:
                if let client, let window = windowRef, canSelectScreenText, !isOCRModeEnabled {
                    inputManager.typeMacClipboard(in: window, to: client)
                }
            case .copyText:
                if canSelectScreenText { isOCRModeEnabled.toggle() }
            case .viewOnly: setViewOnly(!isViewOnly)
            case .audio: showingAudio = true
            case .media: openMediaLibrary()
            case .power: openPowerControls()
            case .settings: openSettings()
            }
        }
    }

    private var fullscreenToolbar: some View {
        // Keep the reveal area and buttons in one hover region so moving onto a button
        // does not dismiss the bar. The rest of the video still receives pointer input.
        VStack(spacing: 0) {
            Color.clear.frame(height: 28)
            if showFullscreenControls {
                viewerToolbar
                    .padding(6)
                    .background(powerProfile.overlaySurface(.regularMaterial), in: Capsule())
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 3)
                    .padding(.bottom, 6)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onHover { hovering in
            fullscreenHoverTask?.cancel()
            if hovering {
                fullscreenHoverTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    guard !Task.isCancelled, isFullscreen else { return }
                    withAnimation(.easeOut(duration: 0.15)) { showFullscreenControls = true }
                }
            } else {
                withAnimation(.easeOut(duration: 0.15)) { showFullscreenControls = false }
            }
        }
        .onDisappear {
            fullscreenHoverTask?.cancel()
            showFullscreenControls = false
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func openSettings() {
        guard !showingManualConnect, passwordPrompt == nil, !isShowingOCRResult,
              powerControls == nil, mediaLibrary == nil, !isConnecting else { return }
        showingConnections = false
        showingSettings = true
    }

    private func openMediaLibrary() {
        let manager = kvmDeviceManager
        let input = inputManager
        guard !input.isViewOnly, !isReconnecting, let device = manager.connectedDevice,
              let client = manager.glkvmClient, powerControls == nil, mediaLibrary == nil else { return }
        let deviceID = device.id
        input.releaseExclusiveControl()
        mediaLibrary = MediaLibrary(target: device.displayName, client: client) {
            manager.connectedDevice?.id == deviceID && manager.glkvmClient === client && !input.isViewOnly
        }
    }

    private func openPowerControls() {
        let manager = kvmDeviceManager
        let input = inputManager
        guard !input.isViewOnly, !isReconnecting, let device = manager.connectedDevice,
              let client = manager.glkvmClient else { return }
        let deviceID = device.id
        input.releaseExclusiveControl()
        powerControls = ATXPower(
            target: "\(device.displayName) (\(device.connectionString))",
            read: { try await client.getAtxState() },
            press: { try await client.performATXAction($0) },
            isCurrent: {
                manager.connectedDevice?.id == deviceID && manager.glkvmClient === client && !input.isViewOnly
            }
        )
    }

    /// Handles ⌃⌘C intercepted during keyboard capture for this window.
    private func toggleCleanViewFromShortcut(_ note: Notification) {
        if let window = note.object as? NSWindow, windowRef !== window { return }
        guard !isFullscreen else { return }
        isCleanView.toggle()
    }

    /// Not published in full screen, so the View menu item is disabled there.
    private var focusedCleanViewBinding: Binding<Bool>? {
        isFullscreen ? nil : $isCleanView
    }

    /// Published to the View menu only while connected, so the menu item is disabled otherwise.
    private var focusedViewOnlyBinding: Binding<Bool>? {
        guard isConnected else { return nil }
        return Binding(get: { inputManager.isViewOnly }, set: { setViewOnly($0) })
    }

    /// The view-only gate lives in the shared InputManager.
    private var isViewOnly: Bool {
        inputManager.isViewOnly
    }

    private func connectToDevice(_ device: KVMDevice, password: String? = nil, twoFactorCode: String? = nil,
                                 rememberPassword: Bool? = nil) {
        guard let attempt = kvmDeviceManager.beginConnectionAttempt() else { return }
        Task { @MainActor in
            defer { kvmDeviceManager.endConnectionAttempt(attempt) }
            do {
                let connectedDevice = try await kvmDeviceManager.connectToDevice(
                    device, attempt: attempt, password: password, twoFactorCode: twoFactorCode,
                    rememberPassword: rememberPassword)
                guard kvmDeviceManager.isCurrentAttempt(attempt) else { return }
                deviceChoice = connectedDevice
                isConnected = true
                showingConnections = false

                do {
                    try await kvmDeviceManager.finishConnection(to: connectedDevice, attempt: attempt, prepareInput: { client in
                        inputManager.setGLKVMClient(client)
                        inputManager.startFullInputCapture()
                    }) {
#if canImport(WebRTC)
                        let client = kvmDeviceManager.glkvmClient
                        let turn = try? await client?.getTurnCredentials()
                        guard kvmDeviceManager.isCurrentAttempt(attempt),
                              kvmDeviceManager.glkvmClient === client else { return }
                        // A re-login can still have the previous WebRTC session.
                        webRTCManager.disconnect()
                        try await webRTCManager.connect(to: connectedDevice, turnCredentials: turn)
#endif
                    }
                } catch {
                    guard kvmDeviceManager.isCurrentAttempt(attempt), !(error is CancellationError) else { return }
                    print("WebRTC connect failed (API is still connected): \(error)")
                }
            } catch let mismatch as DeviceCertificateMismatch {
                guard kvmDeviceManager.isCurrentAttempt(attempt) else { return }
                if let connected = kvmDeviceManager.connectedDevice, mismatch.concerns(connected) {
                    endSession()
                }
                pendingCertificateChange = PendingCertificateChange(device: device, password: password,
                    twoFactorCode: twoFactorCode, rememberPassword: rememberPassword, mismatch: mismatch)
            } catch {
                guard kvmDeviceManager.isCurrentAttempt(attempt), !(error is CancellationError) else { return }
                if let kvmError = error as? KVMError, kvmError.promptsForPassword {
                    // Prefill only. The password is sent when the user clicks Connect.
                    let savedPassword = kvmError == .passwordRejected ? nil : await kvmDeviceManager.savedPassword(for: device)
                    guard kvmDeviceManager.isCurrentAttempt(attempt) else { return }
                    // With 2FA, keep what was typed: the code may be what was missing or wrong.
                    pendingPassword = (kvmError.needsTwoFactorCode ? password : nil) ?? savedPassword ?? ""
                    pendingTwoFactorCode = ""
                    pendingRememberPassword = rememberPassword ?? kvmDeviceManager.hasSavedPassword(for: device)
                    passwordPrompt = PasswordPrompt(
                        device: device,
                        message: kvmError.passwordPromptMessage(for: device, prefilled: password == nil && savedPassword != nil),
                        needsTwoFactorCode: kvmError.needsTwoFactorCode)
                } else {
                    print("Failed to connect: \(error)")
                    isConnected = false
                    connectionErrorMessage = describeConnectionError(error)
                }
            }
        }
    }

    private var recoverySignal: SessionRecovery.Signal {
        let session = kvmDeviceManager.glkvmClient.map(ObjectIdentifier.init)
        if isSystemSleeping || isVideoRenderingPaused || webRTCManager.isStreamPausedForBackground {
            return .init(session: session, healthy: true, interrupted: false)
        }
        let healthy = webRTCManager.isConnected && !webRTCManager.isStreamStalled &&
            !inputManager.isGLKVMWebSocketLost && !webRTCManager.signalingLost
        let lost = webRTCManager.isStreamStalled || inputManager.isGLKVMWebSocketLost ||
            (webRTCManager.hasEverConnectedToStream && !webRTCManager.isConnected) ||
            webRTCManager.signalingLost || webRTCManager.connectFailureMessage != nil
        return .init(session: session,
                     healthy: healthy, interrupted: lost && !isReconnecting && !isConnecting)
    }

    private func recoverSession(device: KVMDevice?, client: GLKVMClient?) async -> SessionRecovery.Result {
        guard let device, let client else { return .retry }
        func current() -> Bool {
            !Task.isCancelled && kvmDeviceManager.glkvmClient === client && kvmDeviceManager.connectedDevice?.id == device.id
        }
        guard current(), !isConnecting, !isReconnecting else { return .retry }
        do {
            try await client.authCheck()
        } catch GLKVMClient.ClientError.httpError(let status, _) where status == 401 || status == 403 {
            return .attention("Your session expired. Choose Reconnect to sign in.")
        } catch is DeviceCertificateMismatch {
            return .attention("The KVM certificate changed. Choose Reconnect to review it.")
        } catch {
            return .retry
        }
        guard current() else { return .retry }
        await inputManager.reconnectGLKVMWebSocket()
        guard current() else { return .retry }
        let turn = try? await client.getTurnCredentials()
        guard current() else { return .retry }
        await webRTCManager.reconnect(to: device, turnCredentials: turn)
        return .negotiating
    }

    /// Rebuilds the device WebSocket (input, and what keeps the streamer running) and the
    /// WebRTC session. If the device no longer accepts the session token, e.g. after kvmd
    /// restarted, it goes through the normal connect path instead, which asks for the password.
    private func reconnectToConnectedDevice() {
        guard !isConnecting, !isReconnecting, let device = kvmDeviceManager.connectedDevice else { return }
        sessionRecovery.stop()
        let client = kvmDeviceManager.glkvmClient
        isReconnecting = true
        Task { @MainActor in
            defer { isReconnecting = false }
            let rejected = if let client { await isSessionRejected(by: client) } else { false }
            guard client === kvmDeviceManager.glkvmClient else { return }
            if rejected {
                connectToDevice(device)
                return
            }
            await inputManager.reconnectGLKVMWebSocket()
            guard client === kvmDeviceManager.glkvmClient else { return }
            let turn = try? await client?.getTurnCredentials()
            guard client === kvmDeviceManager.glkvmClient else { return }
            await webRTCManager.reconnect(to: device, turnCredentials: turn)
        }
    }

    /// True only if the device answered and refused the token, or presented a changed
    /// certificate (the connect path then shows the certificate warning). Other failures, such
    /// as the device still restarting, are left to the reconnect to report.
    private func isSessionRejected(by client: GLKVMClient) async -> Bool {
        do {
            try await client.authCheck()
            return false
        } catch GLKVMClient.ClientError.httpError(let statusCode, _) {
            return statusCode == 401 || statusCode == 403
        } catch is DeviceCertificateMismatch {
            return true
        } catch {
            return false
        }
    }

    private func presentDeviceForm(savingOnly: Bool) {
        guard !showingManualConnect, passwordPrompt == nil, !showingSettings,
              powerControls == nil, mediaLibrary == nil, !isConnecting else { return }
        savingDeviceOnly = savingOnly
        savedDeviceAddress = nil
        manualHostPort = ""
        manualPort = "443"
        manualPassword = ""
        showingConnections = true
        showingManualConnect = true
    }

    private func manualConnect(customName: String) {
        guard let address = KVMAddress(manualHostPort, port: manualPort) else { return }
        if savingDeviceOnly {
            let device = kvmDeviceManager.saveManualDevice(host: address.host, port: address.port, customName: customName)
            savedDeviceAddress = device.connectionString
            deviceChoice = device
            return
        }
        let device = kvmDeviceManager.addManualDevice(host: address.host, port: address.port, type: .glinetComet, customName: customName)
        deviceChoice = device

        let password = manualPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        connectToDevice(device, password: password.isEmpty ? nil : password)
    }

    private func describeConnectionError(_ error: Error) -> String {
        String(describing: error)
    }

    @discardableResult
    private func handleOpenRequest() -> Bool {
        guard let target = kvmDeviceManager.takeOpenRequest() else { return false }
        NSApp.activate(ignoringOtherApps: true)
        windowRef?.makeKeyAndOrderFront(nil)
        deviceChoice = target
        showingConnections = false
        if isConnected, let current = kvmDeviceManager.connectedDevice {
            if current.matches(host: target.host, port: target.port) { return true }
            endSession()
            showingConnections = false
        }
        connectToDevice(target)
        return true
    }

    private func handleDisconnectRequest() {
        guard let request = kvmDeviceManager.takeDisconnectRequest() else { return }
        guard kvmDeviceManager.shouldDisconnect(for: request.target) else { return }
        endSession(showConnectionsOverlay: !showingSettings)
    }

    private func forgetSelectedDevice(_ device: KVMDevice) {
        guard device.id.hasPrefix("saved-"),
              kvmDeviceManager.connectedDevice?.matches(host: device.host, port: device.port) != true else { return }
        kvmDeviceManager.forgetDevice(device)
        if deviceChoice?.id == device.id { deviceChoice = nil }
    }

    private func toggleConnection() {
        if isConnected {
            endSession()
        } else if let device = selectedDevice {
            connectToDevice(device)
        }
    }

    /// Closes the current session completely: video, HID, the device client and input capture.
    private func endSession(showConnectionsOverlay: Bool = true) {
        sessionRecovery.stop()
        backgroundPauseTask?.cancel()
        backgroundPauseTask = nil
        powerProfile.setActiveStream(false)
        webRTCManager.setStatsPollingEnabled(false)
        isVideoRenderingPaused = false
        webRTCManager.setVideoRenderingPaused(false)
        webRTCManager.disconnect(endingSession: true)

        let client = kvmDeviceManager.glkvmClient
        Task {
            if let client {
                await powerProfile.restoreKVMThrottleIfNeeded { try await client.setStreamerParams($0) }
            }
            try? await client?.setHidConnected(false)
        }

        kvmDeviceManager.disconnectFromDevice()
        inputManager.setGLKVMClient(nil)
        inputManager.stopFullInputCapture()
        isConnected = false
        showingConnections = showConnectionsOverlay
    }
    
    private var hasViewerOverlay: Bool {
        showingAudio || showingSettings || showingConnections || showingManualConnect || passwordPrompt != nil ||
            isShowingOCRResult || mediaLibrary != nil || powerControls != nil || inputManager.pasteErrorMessage != nil
    }

    private var canSelectScreenText: Bool {
        isConnected && webRTCManager.isConnected && !isConnecting && !isReconnecting &&
            !webRTCManager.isStreamStalled && !hasViewerOverlay
    }

    @MainActor
    private func fitWindowToGuest() {
        guard let videoSize = webRTCManager.videoSize,
              videoSize.width > 0,
              videoSize.height > 0 else { return }
        guard let window = windowRef ?? NSApp.keyWindow else { return }

        let currentFrame = window.frame
        let currentLayout = window.contentLayoutRect

        let deltaW = currentFrame.size.width - currentLayout.size.width
        let deltaH = currentFrame.size.height - currentLayout.size.height

        var desiredLayoutW = CGFloat(videoSize.width)
        var desiredLayoutH = CGFloat(videoSize.height)

        if let screen = window.screen ?? NSScreen.main {
            let maxLayoutW = max(100, screen.visibleFrame.size.width - deltaW)
            let maxLayoutH = max(100, screen.visibleFrame.size.height - deltaH)
            let scale = min(1.0, maxLayoutW / desiredLayoutW, maxLayoutH / desiredLayoutH)
            desiredLayoutW = floor(desiredLayoutW * scale)
            desiredLayoutH = floor(desiredLayoutH * scale)
        }

        var newFrame = currentFrame
        newFrame.size = NSSize(width: desiredLayoutW + deltaW, height: desiredLayoutH + deltaH)
        newFrame.origin.y += currentFrame.size.height - newFrame.size.height
        // Keep the top-left corner unless the larger window would stick out of the screen.
        window.setFrame(WindowSizeController.frame(newFrame, keptOnScreenOf: window), display: true, animate: true)
    }

    /// View-only mode closes InputManager's gate, which stops keyboard and mouse capture
    /// through the regular stop paths, so no keyboard, mouse, scroll or paste input reaches
    /// the remote. Control mode resumes capture, unless an overlay currently pauses it.
    @MainActor
    private func setViewOnly(_ viewOnly: Bool) {
        guard inputManager.isViewOnly != viewOnly else { return }
        inputManager.setViewOnly(viewOnly)

        guard !viewOnly, isConnected else { return }

        if isInputCapturePausedForUI {
            pausedCaptureKeyboardWasEnabled = true
            pausedCaptureMouseWasEnabled = true
        } else {
            inputManager.startFullInputCapture()
        }
    }

    @MainActor
    private func updateInputCaptureForUIOverlays() {
        // The paste error alert counts too, so its keyboard input is not sent to the remote.
        let overlayOpen = hasViewerOverlay || isOCRModeEnabled
        if inputManager.usesExclusiveKeyboard {
            if overlayOpen && (inputManager.hasExclusiveControl || inputManager.isPasteInProgress) {
                inputManager.releaseHeldInput()
            }
            isInputCapturePausedForUI = false
            pausedCaptureKeyboardWasEnabled = nil
            pausedCaptureMouseWasEnabled = nil
            return
        }

        if overlayOpen {
            if isInputCapturePausedForUI == false {
                pausedCaptureKeyboardWasEnabled = inputManager.isKeyboardCaptureEnabled
                pausedCaptureMouseWasEnabled = inputManager.isMouseCaptureEnabled

                if inputManager.isKeyboardCaptureEnabled {
                    inputManager.stopKeyboardCapture()
                }
                if inputManager.isMouseCaptureEnabled {
                    inputManager.stopMouseCapture()
                }

                isInputCapturePausedForUI = true
            }
            return
        }

        guard isInputCapturePausedForUI else { return }

        if isConnected, !isViewOnly {
            if let wasKeyboard = pausedCaptureKeyboardWasEnabled {
                if wasKeyboard {
                    inputManager.startKeyboardCapture()
                }
            }
            if let wasMouse = pausedCaptureMouseWasEnabled {
                if wasMouse {
                    inputManager.startMouseCapture()
                }
            }
        }

        pausedCaptureKeyboardWasEnabled = nil
        pausedCaptureMouseWasEnabled = nil
        isInputCapturePausedForUI = false
    }
}

/// What the password sheet shows. Presented as the sheet's item, because a sheet shown with a
/// flag can be built from the values these had before the prompt was set up.
private struct PasswordPrompt: Identifiable {
    let id = UUID()
    let device: KVMDevice
    let message: String
    let needsTwoFactorCode: Bool
}

/// A connection stopped because the device's certificate changed, kept so that
/// "Trust New Certificate" can retry it with the same password and Remember choice.
private struct PendingCertificateChange {
    let device: KVMDevice
    let password: String?
    let twoFactorCode: String?
    let rememberPassword: Bool?
    let mismatch: DeviceCertificateMismatch
}

/// Warns that a device's certificate changed and offers to trust the new one.
/// A separate modifier keeps `ContentView.body` small enough to type-check quickly.
private struct CertificateChangeAlert: ViewModifier {
    @Binding var change: PendingCertificateChange?
    let onTrust: (PendingCertificateChange) -> Void

    func body(content: Content) -> some View {
        content.alert(
            "Device Certificate Changed",
            isPresented: Binding(
                get: { change != nil },
                set: { if !$0 { change = nil } }
            ),
            presenting: change
        ) { pending in
            Button("Trust New Certificate", role: .destructive) {
                change = nil
                onTrust(pending)
            }
            Button("Cancel", role: .cancel) {
                change = nil
            }
        } message: { pending in
            Text(pending.mismatch.warningMessage)
        }
    }
}

/// Shows the running paste with a Cancel button. It appears after a short delay, so a short
/// paste that finishes quickly does not flash it.
private struct PasteProgressIndicator: View {
    @Environment(InputManager.self) var inputManager
    @Environment(PowerProfile.self) var powerProfile
    let isCleanView: Bool

    @State private var isShown = false

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)

            if let progress = inputManager.pasteProgress {
                if isShown && !isCleanView {
                    HStack(spacing: 10) {
                        ProgressView(
                            value: Double(progress.typedCharacters),
                            total: Double(max(progress.totalCharacters, 1))
                        )
                        .frame(width: 120)

                        Text("Pasting \(progress.typedCharacters.formatted()) of \(progress.totalCharacters.formatted()) characters")
                            .font(.callout)
                            .monospacedDigit()

                        Button("Cancel") {
                            inputManager.cancelPaste()
                        }
                        .keyboardShortcut(.cancelAction)
                        .help("Stop typing the clipboard on the remote (Esc)")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(powerProfile.overlaySurface(.ultraThinMaterial))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .padding(.bottom, 12)
                    .transition(.opacity)
                } else {
                    // Keep Escape available for a menu paste without keyboard capture.
                    Button("Cancel") {
                        inputManager.cancelPaste()
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: inputManager.pasteProgress == nil) {
            isShown = false
            guard inputManager.pasteProgress != nil else { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                isShown = true
            }
        }
    }
}

private struct WindowAspectRatioSetter: NSViewRepresentable {
    let videoSize: CGSize?
    @Binding var isCleanView: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let window = nsView.window else { return }

        if context.coordinator.didConfigureWindow == false {
            context.coordinator.didConfigureWindow = true
            let coordinator = context.coordinator
            DispatchQueue.main.async {
                window.titlebarAppearsTransparent = false
                window.styleMask.remove(.fullSizeContentView)
                coordinator.attach(to: window)
            }
        }

        context.coordinator.cleanViewBinding = $isCleanView
        if context.coordinator.isCleanViewApplied != isCleanView {
            let coordinator = context.coordinator
            let requested = isCleanView
            // Read the frame now: SwiftUI can still adjust the window size for this update
            // before the deferred change runs.
            let frame = window.frame
            DispatchQueue.main.async {
                if requested {
                    coordinator.enterCleanView(window: window, frameBeforeChange: frame)
                } else {
                    coordinator.exitCleanView(window: window, videoFrame: frame)
                }
                // Clean view is refused in full screen; keep the toggle in sync with the window.
                if coordinator.isCleanViewApplied != requested {
                    coordinator.cleanViewBinding?.wrappedValue = coordinator.isCleanViewApplied
                }
            }
        }

        guard let videoSize, videoSize.width > 0, videoSize.height > 0 else {
            if context.coordinator.lastAspect != nil {
                context.coordinator.lastAspect = nil
                context.coordinator.didInitialResizeForAspect = false
                context.coordinator.videoAspect = nil
            }
            return
        }

        let aspect = NSSize(width: videoSize.width, height: videoSize.height)
        if let last = context.coordinator.lastAspect {
            let dw = abs(last.width - aspect.width)
            let dh = abs(last.height - aspect.height)
            if dw < 1, dh < 1 {
                return
            }
        }

        context.coordinator.lastAspect = aspect
        context.coordinator.videoAspect = Double(aspect.width / aspect.height)

        if context.coordinator.didInitialResizeForAspect == false {
            context.coordinator.didInitialResizeForAspect = true

            let currentFrame = window.frame
            let currentLayout = context.coordinator.videoLayoutSize(of: window)
            let deltaH = currentFrame.size.height - currentLayout.height

            if currentLayout.width > 0 {
                let desiredLayoutHeight = currentLayout.width * (aspect.height / aspect.width)
                if desiredLayoutHeight.isFinite, desiredLayoutHeight > 0 {
                    var newFrame = currentFrame
                    newFrame.size.height = desiredLayoutHeight + deltaH
                    DispatchQueue.main.async {
                        window.setFrame(newFrame, display: true)
                    }
                }
            }
        }
    }

    @MainActor final class Coordinator: NSObject {
        var lastAspect: NSSize?
        var didInitialResizeForAspect: Bool = false
        var didConfigureWindow: Bool = false

        weak var window: NSWindow?
        nonisolated(unsafe) weak var forwardedDelegate: NSWindowDelegate?
        var videoAspect: Double?

        private var storedWindowedTitlebarAppearsTransparent: Bool?
        private var storedWindowedStyleMaskHadFullSizeContentView: Bool?
        private var storedWindowedTitleVisibility: NSWindow.TitleVisibility?
        private var storedWindowedToolbarIsVisible: Bool?

        /// Window state saved when entering clean view and restored when leaving it.
        private struct CleanViewRestoreState {
            /// Where the video sat inside the window frame with chrome, in window coordinates,
            /// and how much larger the frame was than the video area.
            let videoOrigin: NSPoint
            let chromeSize: NSSize
            let styleMaskHadFullSizeContentView: Bool
            let titlebarAppearsTransparent: Bool
            let titleVisibility: NSWindow.TitleVisibility
            let toolbarIsVisible: Bool?
            let hasShadow: Bool
            let isMovable: Bool
        }

        private var cleanViewRestoreState: CleanViewRestoreState?
        var cleanViewBinding: Binding<Bool>?

        var isCleanViewApplied: Bool {
            cleanViewRestoreState != nil
        }

        /// The window area used by the video. In clean view it includes the hidden title bar.
        func videoLayoutSize(of window: NSWindow) -> NSSize {
            isCleanViewApplied ? window.frame.size : window.contentLayoutRect.size
        }

        func attach(to window: NSWindow) {
            if self.window === window {
                return
            }

            self.window = window
            forwardedDelegate = window.delegate
            window.delegate = self

            if storedWindowedTitlebarAppearsTransparent == nil {
                storedWindowedTitlebarAppearsTransparent = window.titlebarAppearsTransparent
                storedWindowedStyleMaskHadFullSizeContentView = window.styleMask.contains(.fullSizeContentView)
                storedWindowedTitleVisibility = window.titleVisibility
                storedWindowedToolbarIsVisible = window.toolbar?.isVisible
            }
        }

        private func applyFullscreenChrome(window: NSWindow) {
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.styleMask.insert(.fullSizeContentView)
            window.toolbar?.isVisible = false
            window.titlebarSeparatorStyle = .none
        }

        private func restoreWindowedChrome(window: NSWindow) {
            if let stored = storedWindowedTitlebarAppearsTransparent {
                window.titlebarAppearsTransparent = stored
            }
            if let hadFullSize = storedWindowedStyleMaskHadFullSizeContentView {
                if hadFullSize {
                    window.styleMask.insert(.fullSizeContentView)
                } else {
                    window.styleMask.remove(.fullSizeContentView)
                }
            }
            if let stored = storedWindowedTitleVisibility {
                window.titleVisibility = stored
            }
            if let stored = storedWindowedToolbarIsVisible {
                window.toolbar?.isVisible = stored
            }
            window.titlebarSeparatorStyle = .automatic
        }

        /// Clean view hides all window chrome so only the video is visible: title bar, title,
        /// traffic lights, toolbar and shadow. The window keeps its title bar style bit so it
        /// can still become key, stays resizable by its edges, and keeps the video at the same
        /// place on screen. Only window properties change, so the stream and session are
        /// untouched. Leaving clean view restores the saved chrome around the video's current
        /// position and size.
        func enterCleanView(window: NSWindow, frameBeforeChange: NSRect) {
            guard cleanViewRestoreState == nil,
                  window.styleMask.contains(.fullScreen) == false else { return }

            let layout = window.contentLayoutRect
            let chromeSize = NSSize(
                width: window.frame.width - layout.width,
                height: window.frame.height - layout.height
            )
            let videoFrame = NSRect(
                x: frameBeforeChange.minX + layout.minX,
                y: frameBeforeChange.minY + layout.minY,
                width: frameBeforeChange.width - chromeSize.width,
                height: frameBeforeChange.height - chromeSize.height
            )

            cleanViewRestoreState = CleanViewRestoreState(
                videoOrigin: layout.origin,
                chromeSize: chromeSize,
                styleMaskHadFullSizeContentView: window.styleMask.contains(.fullSizeContentView),
                titlebarAppearsTransparent: window.titlebarAppearsTransparent,
                titleVisibility: window.titleVisibility,
                toolbarIsVisible: window.toolbar?.isVisible,
                hasShadow: window.hasShadow,
                isMovable: window.isMovable
            )

            window.toolbar?.isVisible = false
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarSeparatorStyle = .none
            setStandardWindowButtonsHidden(true, window: window)
            window.hasShadow = false
            // The hidden title bar still moves the window when dragged, even where the video
            // view lies on top of it. Drags there must go to the remote instead.
            window.isMovable = false
            window.setFrame(videoFrame, display: true)
        }

        /// Restores the chrome. With a `videoFrame` (the clean window's frame), the chrome is
        /// added around it so the video keeps its place and size, mirroring how entering works.
        func exitCleanView(window: NSWindow, videoFrame: NSRect?) {
            guard let state = cleanViewRestoreState else { return }
            cleanViewRestoreState = nil

            window.hasShadow = state.hasShadow
            window.isMovable = state.isMovable
            setStandardWindowButtonsHidden(false, window: window)
            if state.styleMaskHadFullSizeContentView == false {
                window.styleMask.remove(.fullSizeContentView)
            }
            window.titleVisibility = state.titleVisibility
            window.titlebarAppearsTransparent = state.titlebarAppearsTransparent
            window.titlebarSeparatorStyle = .automatic
            if let visible = state.toolbarIsVisible {
                window.toolbar?.isVisible = visible
            }
            guard let videoFrame else { return }

            var frame = NSRect(
                x: videoFrame.minX - state.videoOrigin.x,
                y: videoFrame.minY - state.videoOrigin.y,
                width: videoFrame.width + state.chromeSize.width,
                height: videoFrame.height + state.chromeSize.height
            )
            // Keep the returning title bar below the menu bar when the video touches the top.
            if let visible = window.screen?.visibleFrame, frame.maxY > visible.maxY {
                frame.origin.y = max(visible.maxY - frame.height, visible.minY)
            }
            window.setFrame(frame, display: true)
        }

        private func setStandardWindowButtonsHidden(_ hidden: Bool, window: NSWindow) {
            for type: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(type)?.isHidden = hidden
            }
        }

        private func adjustFrameToVideoAspect(window: NSWindow) {
            guard let aspect = videoAspect, aspect.isFinite, aspect > 0 else { return }

            let currentFrame = window.frame
            let currentLayout = videoLayoutSize(of: window)

            let deltaH = currentFrame.size.height - currentLayout.height

            guard currentLayout.width > 0 else { return }

            let desiredLayoutH = currentLayout.width / aspect
            guard desiredLayoutH.isFinite, desiredLayoutH > 0 else { return }

            var newFrame = currentFrame
            newFrame.size.height = desiredLayoutH + deltaH
            newFrame.origin.y += currentFrame.size.height - newFrame.size.height
            window.setFrame(newFrame, display: true, animate: false)
        }
    }
}

extension WindowAspectRatioSetter.Coordinator: NSWindowDelegate {
    override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) {
            return true
        }
        return forwardedDelegate?.responds(to: aSelector) ?? false
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        forwardedDelegate
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard let aspect = videoAspect else { return frameSize }

        let currentFrame = sender.frame.size
        let currentLayout = videoLayoutSize(of: sender)

        let deltaW = currentFrame.width - currentLayout.width
        let deltaH = currentFrame.height - currentLayout.height

        let proposedLayoutW = frameSize.width - deltaW
        let proposedLayoutH = frameSize.height - deltaH

        guard proposedLayoutW > 0, proposedLayoutH > 0 else { return frameSize }

        let dw = abs(frameSize.width - currentFrame.width)
        let dh = abs(frameSize.height - currentFrame.height)

        let constrained: NSSize
        if dw >= dh {
            let desiredLayoutH = proposedLayoutW / aspect
            constrained = NSSize(width: frameSize.width, height: desiredLayoutH + deltaH)
        } else {
            let desiredLayoutW = proposedLayoutH * aspect
            constrained = NSSize(width: desiredLayoutW + deltaW, height: frameSize.height)
        }

        if let forwardedDelegate,
           forwardedDelegate.responds(to: #selector(NSWindowDelegate.windowWillResize(_:to:))) {
            return forwardedDelegate.windowWillResize?(sender, to: constrained) ?? constrained
        }

        return constrained
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        // Full screen can still be requested from the View menu while in clean view. Bring the
        // chrome back first; macOS restores the window frame when full screen ends.
        if let window = notification.object as? NSWindow, isCleanViewApplied {
            exitCleanView(window: window, videoFrame: nil)
            cleanViewBinding?.wrappedValue = false
        }
        forwardedDelegate?.windowWillEnterFullScreen?(notification)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else {
            forwardedDelegate?.windowDidEnterFullScreen?(notification)
            return
        }
        applyFullscreenChrome(window: window)
        forwardedDelegate?.windowDidEnterFullScreen?(notification)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else {
            forwardedDelegate?.windowDidExitFullScreen?(notification)
            return
        }
        restoreWindowedChrome(window: window)

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.adjustFrameToVideoAspect(window: window)
        }

        forwardedDelegate?.windowDidExitFullScreen?(notification)
    }
}

private struct WindowTitleSetter: View {
    let title: String
    let isCleanView: Bool
    let compactTitle: Bool
    let isFullscreen: Bool
    @State private var last = LastApplied()

    var body: some View {
        WindowObserver(reportInitial: true) { apply(to: $0) }
            .onChange(of: title) { _, _ in apply(to: last.window) }
            .onChange(of: isCleanView) { _, _ in apply(to: last.window) }
            .onChange(of: compactTitle) { _, _ in apply(to: last.window) }
            .onChange(of: isFullscreen) { _, _ in apply(to: last.window) }
    }

    private func apply(to window: NSWindow?) {
        guard let window else { return }
        guard last.window !== window
            || last.title != title
            || last.isCleanView != isCleanView
            || last.compactTitle != compactTitle
            || last.isFullscreen != isFullscreen else { return }
        last.window = window
        last.title = title
        last.isCleanView = isCleanView
        last.compactTitle = compactTitle
        last.isFullscreen = isFullscreen
        DispatchQueue.main.async {
            if window.title != title { window.title = title }
            if !window.styleMask.contains(.fullScreen), !isCleanView {
                let visibility: NSWindow.TitleVisibility = compactTitle ? .hidden : .visible
                if window.titleVisibility != visibility { window.titleVisibility = visibility }
            }
        }
    }

    @MainActor private final class LastApplied {
        weak var window: NSWindow?
        var title: String?
        var isCleanView: Bool?
        var compactTitle: Bool?
        var isFullscreen: Bool?
    }
}

struct ConnectionsPopoverView: View {
    @Binding var selectedDevice: KVMDevice?

    let isConnected: Bool
    let isScanning: Bool
    let devices: [KVMDevice]
    let connectedDevice: KVMDevice?
    let selectedDeviceHasSavedPassword: Bool
    var isRenderingPaused: Bool = false

    let onScan: () -> Void
    let savedDeviceAddress: String?
    let onAddDevice: () -> Void
    let onToggleConnection: () -> Void
    let onForgetSelectedDevice: (KVMDevice) -> Void
    let onForgetSelectedPassword: (KVMDevice) -> Void

    let isConnecting: Bool
    let onClose: () -> Void

    private var otherActiveDevice: KVMDevice? {
        guard let connectedDevice, connectedDevice.id != selectedDevice?.id else { return nil }
        return connectedDevice
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            panel.fixedSize(horizontal: false, vertical: true)
            ScrollView { panel }
        }
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 18))
        .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(.primary.opacity(0.1)))
        .shadow(color: .black.opacity(0.16), radius: 22, y: 8)
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "display.2")
                    .font(.system(size: 21, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 42, height: 42)
                    .background(Color.accentColor.gradient, in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 3) {
                    Text("Connections").font(.title2.bold())
                    HStack(spacing: 6) {
                        Circle().fill(isConnected ? Color.green : Color.secondary).frame(width: 7, height: 7)
                        Text(isConnected ? "Connected" : isConnecting ? "Connecting…" : "Disconnected")
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                }
                Spacer()
                Button(action: onClose) { Image(systemName: "xmark.circle.fill").font(.title3) }
                    .keyboardShortcut(.cancelAction).accessibilityLabel("Close connections").help("Close")
            }
            .buttonStyle(.borderless)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Devices").font(.headline)
                    Spacer()
                    Button(action: onScan) {
                        Label(isScanning ? "Scanning…" : "Scan", systemImage: "arrow.clockwise")
                    }
                    .disabled(isScanning || isConnecting)
                    Button(action: onAddDevice) { Label("Add Device…", systemImage: "plus") }
                        .disabled(isConnecting)
                }
                if let savedDeviceAddress {
                    Label("Saved \(savedDeviceAddress)", systemImage: "checkmark.circle.fill")
                        .font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            ConnectionsDeviceControls(
                selectedDevice: $selectedDevice,
                devices: devices,
                connectedDevice: connectedDevice,
                isScanning: isScanning,
                isConnecting: isConnecting,
                selectedDeviceHasSavedPassword: selectedDeviceHasSavedPassword,
                onForgetSelectedDevice: onForgetSelectedDevice,
                onForgetSelectedPassword: onForgetSelectedPassword
            )
            if isConnected {
                if let active = otherActiveDevice {
                    Label("Connected to \(active.displayName)", systemImage: "display")
                        .font(.headline).lineLimit(1).help(active.connectionString)
                }
                ConnectionStatisticsView(isRenderingPaused: isRenderingPaused)
                Button(action: onToggleConnection) {
                    Text(otherActiveDevice.map { "Disconnect from \($0.displayName)" } ?? "Disconnect")
                        .lineLimit(1).frame(maxWidth: .infinity)
                }
                .controlSize(.large)
            } else {
                if selectedDevice != nil {
                    Button(action: onToggleConnection) {
                        HStack(spacing: 8) {
                            if isConnecting { ProgressView().controlSize(.small) }
                            Text(isConnecting ? "Connecting…" : "Connect").fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(isConnecting)
                }
            }
        }
        .padding(22)
    }
}

struct ConnectionsDeviceControls: View {
    @Binding var selectedDevice: KVMDevice?
    let devices: [KVMDevice]
    let connectedDevice: KVMDevice?
    let isScanning: Bool
    let isConnecting: Bool
    let selectedDeviceHasSavedPassword: Bool
    let onForgetSelectedDevice: (KVMDevice) -> Void
    let onForgetSelectedPassword: (KVMDevice) -> Void

    @State private var forgettingDevice: KVMDevice?
    @State private var forgettingPassword: KVMDevice?

    var body: some View {
        Group {
            if let device = selectedDevice {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        ConnectionDevicePicker(devices: devices, selection: $selectedDevice)
                            .frame(maxWidth: .infinity)
                        RenameConnectionButton(device: device).fixedSize()
                        let canForget = device.id.hasPrefix("saved-") && device.id != connectedDevice?.id
                        if canForget || selectedDeviceHasSavedPassword {
                            Menu {
                                if selectedDeviceHasSavedPassword {
                                    Button("Forget Password…") { forgettingPassword = device }
                                }
                                if canForget {
                                    Button("Forget Device…", role: .destructive) { forgettingDevice = device }
                                }
                            } label: { Image(systemName: "ellipsis.circle") }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                            .help("Manage device").accessibilityLabel("Manage device")
                        }
                    }
                    HStack {
                        Text(device.connectionString).lineLimit(1).truncationMode(.middle).textSelection(.enabled).help(device.connectionString)
                        Spacer()
                        if selectedDeviceHasSavedPassword {
                            Label("Password saved", systemImage: "key").fixedSize()
                        }
                    }
                    .font(.callout).foregroundStyle(.secondary)
                    AutomaticConnectionToggle(device: device)
                }
                .disabled(isConnecting)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(isScanning ? "Looking for devices…" : "No devices available").font(.headline)
                    Text("Scan the network or choose Add Device to enter a KVM address.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .alert("Forget this device?", isPresented: pending($forgettingDevice), presenting: forgettingDevice) { device in
            Button("Cancel", role: .cancel) {}
            Button("Forget Device", role: .destructive) { onForgetSelectedDevice(device) }
        } message: { device in
            Text("This removes \(device.displayName) and its saved sign-in information and certificate from this Mac.")
        }
        .alert("Forget saved password?", isPresented: pending($forgettingPassword), presenting: forgettingPassword) { device in
            Button("Cancel", role: .cancel) {}
            Button("Forget Password", role: .destructive) { onForgetSelectedPassword(device) }
        } message: { device in
            Text("The password for \(device.displayName) will be removed from Keychain. The device will stay in the list.")
        }
    }

    private func pending(_ device: Binding<KVMDevice?>) -> Binding<Bool> {
        Binding(get: { device.wrappedValue != nil }, set: { if !$0 { device.wrappedValue = nil } })
    }
}

struct ConnectionStatisticsView: View {
    @Environment(WebRTCManager.self) private var webRTCManager
    let isRenderingPaused: Bool
    @State private var showStatistics = false

    private var shouldPollStats: Bool {
        showStatistics && !isRenderingPaused
    }

    var body: some View {
        VStack(spacing: 12) {
            if let size = webRTCManager.videoSize {
                statistic("Resolution", "\(Int(size.width)) × \(Int(size.height))")
            }
            if let fps = webRTCManager.inboundFps {
                statistic("Frame rate", "\(Int(fps.rounded())) fps")
            }
            statistic("Latency", "\(webRTCManager.latency) ms")
            Divider()
            DisclosureGroup(isExpanded: $showStatistics) {
                VStack(spacing: 8) {
                    if let codec = webRTCManager.inboundVideoCodec {
                        let reading = webRTCManager.inboundVideoDecoder.flatMap { $0.isEmpty ? nil : "\(codec) · \($0)" } ?? codec
                        statistic("Codec", reading)
                    }
                    metric("Video bitrate", webRTCManager.inboundVideoKbps, "kbps")
                    metric("Playout delay", webRTCManager.inboundVideoPlayoutDelayMs)
                    metric("Jitter", webRTCManager.inboundVideoJitterMs)
                    metric("Decode time", webRTCManager.inboundVideoDecodeMs)
                    metric("Packets lost", webRTCManager.inboundVideoPacketsLost, "")
                    metric("Round trip (ICE)", webRTCManager.iceCurrentRoundTripTimeMs)
                    if [webRTCManager.inboundAudioKbps, webRTCManager.inboundAudioPlayoutDelayMs,
                        webRTCManager.inboundAudioJitterMs, webRTCManager.inboundAudioPacketsLost,
                        webRTCManager.audioIceCurrentRoundTripTimeMs].contains(where: { $0 != nil }) {
                        Divider()
                        metric("Audio bitrate", webRTCManager.inboundAudioKbps, "kbps")
                        metric("Audio playout delay", webRTCManager.inboundAudioPlayoutDelayMs)
                        metric("Audio jitter", webRTCManager.inboundAudioJitterMs)
                        metric("Audio packets lost", webRTCManager.inboundAudioPacketsLost, "")
                        metric("Audio round trip", webRTCManager.audioIceCurrentRoundTripTimeMs)
                    }
                }
                .padding(.top, 8).font(.callout)
            } label: {
                Text("Stream details")
                    .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation { showStatistics.toggle() }
                    }
            }
        }
        .monospacedDigit()
        .onChange(of: shouldPollStats, initial: true) { _, enabled in
            webRTCManager.setStatsPollingEnabled(enabled)
        }
        .onDisappear {
            webRTCManager.setStatsPollingEnabled(false)
        }
    }

    @ViewBuilder private func metric(_ title: String, _ value: Int?, _ unit: String = "ms") -> some View {
        if let value { statistic(title, unit.isEmpty ? String(value) : "\(value) \(unit)") }
    }

    private func statistic(_ label: String, _ reading: String) -> some View {
        HStack {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(reading)
        }
    }
}

extension PowerProfile {
    func overlaySurface(_ material: Material) -> AnyShapeStyle {
        reduceVisualEffects
            ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor).opacity(0.92))
            : AnyShapeStyle(material)
    }
}

#Preview {
    ContentView()
        .environment(WebRTCManager())
        .environment(InputManager())
        .environment(OCRManager())
        .environment(KVMDeviceManager())
        .environment(SessionRecovery())
        .environment(PowerProfile())
}
