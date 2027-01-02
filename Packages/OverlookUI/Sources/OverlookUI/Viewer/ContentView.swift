import SwiftUI
import Foundation
#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS)
import UIKit
#endif
import OverlookFoundation
import OverlookDevice
import OverlookInput
import OverlookOCR
import OverlookStreaming

public struct ContentView: View {
    @Environment(WebRTCManager.self) var webRTCManager
    @Environment(InputManager.self) var inputManager
    @Environment(OCRManager.self) var ocrManager
    @Environment(SessionRecovery.self) var sessionRecovery
    @Environment(KVMDeviceManager.self) var kvmDeviceManager
    @Environment(PowerProfile.self) var powerProfile

    @State private var session = ViewerSessionCoordinator()

    private var selectedDevice: KVMDevice? { session.selectedDevice(in: sessionContext) }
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

    @State private var toolbarLayout: ContentControlBar.Layout = .minimal
    @State private var showsKeyboard = false
    #if os(visionOS)
    @State private var keyboardStatus = VisionKeyboardStatus()
    @State private var pendingVirtualModifiers: UIKeyModifierFlags = []
    @State private var nextPinchRightClick = false
    @State private var windowGeometryController = VisionWindowGeometryController()
    @State private var visionWindowWidth: CGFloat = VisionWindowPreset.defaultFallbackSize.width
    @State private var backgroundPauseTask: Task<Void, Never>?
    private static let visionOSBackgroundPauseDelay: Duration = .seconds(5)
    #endif
    #if os(iOS) || os(visionOS)
    @Environment(\.scenePhase) private var scenePhase
    #else
    @State private var pausedCaptureKeyboardWasEnabled: Bool?
    @State private var pausedCaptureMouseWasEnabled: Bool?
    @State private var isInputCapturePausedForUI: Bool = false

    @State private var windowRef: NSWindow?

    @State private var isFullscreen: Bool = false
    @State private var isWindowMiniaturized: Bool = false
    @State private var isAppHidden: Bool = false
    @State private var showFullscreenControls: Bool = false
    @State private var isHoveringFullscreenToolbar: Bool = false
    @State private var fullscreenHoverTask: Task<Void, Never>?

    @State private var windowSizeController = WindowSizeController()
    @AppStorage(ShortcutBarCommands.preferenceKey) private var showsShortcutBar = true
    #endif

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(AppAppearance.storageKey) private var appAppearance: String = AppAppearance.system.rawValue
    @State private var lastSyncedKVMTheme: (clientID: ObjectIdentifier, mode: String)?

    private struct ThemeSyncKey: Equatable {
        let clientID: ObjectIdentifier?
        let isConnected: Bool
        let appearance: String
        let colorScheme: ColorScheme
    }

    private struct VideoSignalKey: Equatable {
        let isConnected: Bool
        let webRTCConnected: Bool
        let hasReceivedVideoFrame: Bool
        let isStreamStalled: Bool
        let isSuspended: Bool
        let isVideoRenderingPaused: Bool
    }

    private var videoSignalKey: VideoSignalKey {
        VideoSignalKey(
            isConnected: session.isConnected,
            webRTCConnected: webRTCManager.isConnected,
            hasReceivedVideoFrame: webRTCManager.hasReceivedVideoFrame,
            isStreamStalled: webRTCManager.isStreamStalled,
            isSuspended: session.isSuspended,
            isVideoRenderingPaused: session.isVideoRenderingPaused
        )
    }

    private var themeSyncKey: ThemeSyncKey {
        ThemeSyncKey(
            clientID: kvmDeviceManager.glkvmClient.map(ObjectIdentifier.init),
            isConnected: session.isConnected,
            appearance: appAppearance,
            colorScheme: colorScheme
        )
    }

    public init() {}

    private var sessionContext: ViewerSessionCoordinator.Context {
        .init(
            webRTCManager: webRTCManager,
            inputManager: inputManager,
            kvmDeviceManager: kvmDeviceManager,
            sessionRecovery: sessionRecovery,
            powerProfile: powerProfile
        )
    }

    private var preferredColorScheme: ColorScheme? {
        switch AppAppearance.resolved(from: appAppearance) {
        case .light:
            return .light
        case .dark:
            return .dark
        case .system:
            return nil
        }
    }

    private var windowTitle: String {
        guard let device = kvmDeviceManager.connectedDevice, session.isConnected else { return "Overlook" }
        return "Overlook – \(device.displayName)"
    }

    #if os(macOS)
    private func applyAppAppearance() {
        switch AppAppearance.resolved(from: appAppearance) {
        case .light:
            NSApp.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp.appearance = NSAppearance(named: .darkAqua)
        case .system:
            NSApp.appearance = nil
        }
    }
    #endif

    @MainActor
    private func syncKVMThemeIfNeeded() async {
        guard session.isConnected, let client = kvmDeviceManager.glkvmClient else {
            lastSyncedKVMTheme = nil
            return
        }
        let clientID = ObjectIdentifier(client)
        let mode = AppAppearance.resolved(from: appAppearance)
            .glkvmThemeMode(systemIsDark: colorScheme == .dark)
        if lastSyncedKVMTheme?.clientID == clientID && lastSyncedKVMTheme?.mode == mode {
            return
        }
        // Let NSApp.appearance and SwiftUI's colorScheme settle when switching back to System.
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled, session.isConnected, kvmDeviceManager.glkvmClient === client else { return }
        let settledMode = AppAppearance.resolved(from: appAppearance)
            .glkvmThemeMode(systemIsDark: colorScheme == .dark)
        if lastSyncedKVMTheme?.clientID == clientID && lastSyncedKVMTheme?.mode == settledMode {
            return
        }
        if (try? await client.syncThemeMode(settledMode)) != nil,
           !Task.isCancelled,
           kvmDeviceManager.glkvmClient === client {
            lastSyncedKVMTheme = (clientID, settledMode)
        }
    }

    public var body: some View {
        sessionPresentations(sessionCommands(sessionEvents(sessionContent)))
            #if os(visionOS)
            .environment(windowGeometryController)
            .environment(keyboardStatus)
            #endif
    }

    private var sessionContent: some View {
        #if os(visionOS)
        viewer
            .frame(minWidth: VisionWindowPreset.minWidth, minHeight: VisionWindowPreset.minHeight)
            .ornament(
                visibility: isCleanView ? .visible : .hidden,
                attachmentAnchor: .scene(.topTrailing)
            ) {
                Button("Show Controls", systemImage: "ellipsis.circle.fill") { isCleanView = false }
                    .labelStyle(.iconOnly)
                    .font(.title2)
                    .frame(width: 48, height: 48)
                    .buttonStyle(.borderless)
                    .glassBackgroundEffect(in: Circle())
                    .accessibilityLabel("Show Controls")
            }
            .ornament(
                visibility: !isCleanView || showsKeyboard ? .visible : .hidden,
                attachmentAnchor: .scene(.bottom),
                contentAlignment: .top
            ) {
                VStack(spacing: 12) {
                    if !isCleanView {
                        viewerToolbar
                            .glassBackgroundEffect(in: Capsule())
                    }
                    if showsKeyboard {
                        SpatialVirtualKeyBar(
                            pendingModifiers: $pendingVirtualModifiers,
                            maxWidth: min(920, max(320, visionWindowWidth - 48)),
                            deviceShortcuts: ViewerShortcutBarLayout.deviceShortcutPresets(from: inputManager.deviceShortcuts),
                            canSendChord: { inputManager.canSendKeyChord($0) },
                            onSendKey: { key, modifiers in
                                inputManager.sendSpecialKey(key, modifiers: modifiers)
                            },
                            onSendChord: { keys in
                                keyboardStatus.activity &+= 1
                                inputManager.sendRemoteKeyChord(keys)
                            },
                            onHide: {
                                pendingVirtualModifiers = []
                                showsKeyboard = false
                            }
                        )
                        .glassBackgroundEffect(in: Capsule())
                    }
                }
                .padding(.top, 10)
            }
            .onChange(of: showsKeyboard) { _, showing in
                if !showing { pendingVirtualModifiers = [] }
            }
            .onGeometryChange(for: CGSize.self) { geometry in
                geometry.size
            } action: { size in
                visionWindowWidth = size.width
                toolbarLayout = ContentControlBar.Layout(width: size.width)
                windowGeometryController.windowDidResize(to: size)
            }
            .visionWindowGeometry(controller: windowGeometryController, videoSize: webRTCManager.videoSize)
            .preferredColorScheme(preferredColorScheme)
        #elseif os(iOS)
        VStack(spacing: 0) {
            if !isCleanView {
                viewerToolbar
                    .padding(.horizontal, 8)
                    .background(.bar)
            }
            viewer
        }
        .overlay(alignment: .topTrailing) {
            if isCleanView {
                Button("Show Controls", systemImage: "ellipsis.circle.fill") { isCleanView = false }
                    .labelStyle(.iconOnly)
                    .font(.title2)
                    .frame(width: 44, height: 44)
                    .background(.regularMaterial, in: Circle())
                    .padding(8)
            }
        }
        .statusBarHidden(isCleanView)
        .persistentSystemOverlays(isCleanView ? .hidden : .automatic)
        .onGeometryChange(for: ContentControlBar.Layout.self) { geometry in
            ContentControlBar.Layout(width: geometry.size.width)
        } action: { toolbarLayout = $0 }
        .preferredColorScheme(preferredColorScheme)
        #else
        viewer
        .onGeometryChange(for: ContentControlBar.Layout.self) { geometry in
            ContentControlBar.Layout(width: geometry.size.width)
        } action: { toolbarLayout = $0 }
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
        #endif
    }

    private var showsDisconnectedPlaceholder: Bool {
        !session.isConnected && !webRTCManager.isConnecting && webRTCManager.connectFailureMessage == nil
    }

    private var viewer: some View {
        ZStack(alignment: .trailing) {
            #if os(visionOS)
            VideoSurfaceView(
                isOCRModeEnabled: $isOCRModeEnabled,
                selectedText: $selectedText,
                isShowingOCRResult: $isShowingOCRResult,
                isReconnecting: session.isReconnecting || sessionRecovery.phase == .attempting,
                recoveryMessage: sessionRecovery.phase.message,
                isNoVideoSignal: session.isNoVideoSignal,
                isWakingDisplay: session.isWakingDisplay,
                isViewOnly: isViewOnly,
                onReconnect: { session.reconnectToConnectedDevice(context: sessionContext) },
                onWakeDisplay: { session.wakeDisplay(context: sessionContext) },
                showsKeyboard: $showsKeyboard,
                pendingVirtualModifiers: $pendingVirtualModifiers,
                nextPinchRightClick: $nextPinchRightClick
            )
            .disabled(hasViewerOverlay)
            #elseif os(iOS)
            VideoSurfaceView(
                isOCRModeEnabled: $isOCRModeEnabled,
                selectedText: $selectedText,
                isShowingOCRResult: $isShowingOCRResult,
                isReconnecting: session.isReconnecting || sessionRecovery.phase == .attempting,
                recoveryMessage: sessionRecovery.phase.message,
                isNoVideoSignal: session.isNoVideoSignal,
                isWakingDisplay: session.isWakingDisplay,
                isViewOnly: isViewOnly,
                onReconnect: { session.reconnectToConnectedDevice(context: sessionContext) },
                onWakeDisplay: { session.wakeDisplay(context: sessionContext) },
                showsKeyboard: $showsKeyboard
            )
            .disabled(hasViewerOverlay)
            #else
            VideoSurfaceView(
                isOCRModeEnabled: $isOCRModeEnabled,
                selectedText: $selectedText,
                isShowingOCRResult: $isShowingOCRResult,
                isReconnecting: session.isReconnecting || sessionRecovery.phase == .attempting,
                recoveryMessage: sessionRecovery.phase.message,
                isNoVideoSignal: session.isNoVideoSignal,
                isWakingDisplay: session.isWakingDisplay,
                isViewOnly: isViewOnly,
                onReconnect: { session.reconnectToConnectedDevice(context: sessionContext) },
                onWakeDisplay: { session.wakeDisplay(context: sessionContext) },
                showsKeyboard: $showsKeyboard,
                isConnected: session.isConnected,
                isCleanView: isCleanView,
                showsShortcutBar: $showsShortcutBar
            )
            // Covers the hidden title bar in clean view. Without clean view the content
            // starts below the toolbar, so there is no safe area to ignore.
            .ignoresSafeArea()
            .allowsHitTesting(!hasViewerOverlay)
            #endif

            #if os(macOS)
            if isFullscreen && !showingSettings {
                fullscreenToolbar
            }
            #endif

            if showsDisconnectedPlaceholder {
                #if os(visionOS)
                Color.clear
                #elseif os(iOS)
                Color(uiColor: .systemGroupedBackground).ignoresSafeArea()
                #else
                Rectangle().fill(Color(nsColor: .underPageBackgroundColor).gradient).ignoresSafeArea()
                #endif
                VStack(spacing: 14) {
                    Image(systemName: "display.2").font(.system(size: 42)).foregroundStyle(.secondary)
                    if isConnecting {
                        ProgressView("Connecting to \(selectedDevice?.displayName ?? "KVM")…")
                    } else {
                        Text("Overlook").font(.title.bold())
                        Button("Show Connections", action: showConnections)
                            .buttonStyle(.borderedProminent).controlSize(.large)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            PasteProgressIndicator(isCleanView: isCleanView, bottomClearance: pasteBottomClearance)
        }
        #if os(visionOS)
        .background(showsDisconnectedPlaceholder ? Color.clear : Color.black)
        #endif
    }

    private var pasteBottomClearance: CGFloat {
        #if os(macOS)
        let recovery = ViewerShortcutBarVisibility.showsRecoveryOverlay(
            isNoVideoSignal: session.isNoVideoSignal,
            isStreamPausedForBackground: webRTCManager.isStreamPausedForBackground,
            isGLKVMWebSocketLost: inputManager.isGLKVMWebSocketLost,
            signalingLost: webRTCManager.signalingLost,
            webRTCConnected: webRTCManager.isConnected,
            hasEverConnectedToStream: webRTCManager.hasEverConnectedToStream,
            isStreamStalled: webRTCManager.isStreamStalled,
            isConnecting: webRTCManager.isConnecting || session.isReconnecting || sessionRecovery.phase == .attempting,
            recoveryMessage: sessionRecovery.phase.message
        )
        let showsBar = ViewerShortcutBarVisibility.showsBar(
            isConnected: session.isConnected && webRTCManager.isConnected,
            isCleanView: isCleanView,
            isOCRModeEnabled: isOCRModeEnabled,
            showsRecoveryOverlay: recovery,
            isStreamPausedForBackground: webRTCManager.isStreamPausedForBackground,
            showsShortcutBar: showsShortcutBar
        )
        return (showsBar && !isOCRModeEnabled) ? 56 : 12
        #else
        return 12
        #endif
    }

    private func sessionEvents(_ content: some View) -> some View {
        windowEvents(content)
        .onAppear {
            #if os(macOS)
            applyAppAppearance()
            #endif
            inputManager.setup(with: webRTCManager)
            inputManager.setGLKVMClient(kvmDeviceManager.glkvmClient)
            inputManager.setKeyboardDevice(kvmDeviceManager.connectedDevice)

            updateInputCaptureForUIOverlays()

            if !session.didAutoOpenConnections, !session.isConnected {
                handleDisconnectRequest()
                if handleOpenRequest() {
                    session.didAutoOpenConnections = true
                    return
                }
                if let device = kvmDeviceManager.takeStartupDevice() {
                    session.didAutoOpenConnections = true
                    session.deviceChoice = device
                    connectToDevice(device)
                } else {
                    session.pendingAutoOpenConnections = true
                    scheduleAutoOpenConnectionsIfReady()
                }
            } else {
                handleDisconnectRequest()
                handleOpenRequest()
            }
        }
        .onChange(of: videoSignalKey, initial: true) { _, _ in
            session.syncVideoSignalMonitoring(context: sessionContext)
        }
        .onChange(of: session.recoverySignal(context: sessionContext), initial: true) { _, signal in
            if signal.interrupted {
                #if os(iOS) || os(visionOS)
                inputManager.releaseHeldInput(preservingPaste: true)
                #else
                inputManager.releaseExclusiveControl(preservingPaste: true)
                #endif
            }
            let client = kvmDeviceManager.glkvmClient
            let device = kvmDeviceManager.connectedDevice
            let ctx = sessionContext
            sessionRecovery.update(signal) { await session.recoverSession(device: device, client: client, context: ctx) }
        }
        .onChange(of: kvmDeviceManager.connectedDevice?.id) { _, _ in showingAudio = false }
        .onChange(of: kvmDeviceManager.connectedDevice?.pasteKeymap, initial: true) { _, _ in
            inputManager.setKeyboardDevice(kvmDeviceManager.connectedDevice)
        }
        .onChange(of: kvmDeviceManager.connectedDevice ?? selectedDevice, initial: true) { _, target in
            session.syncAudioDevicePreferences(for: target, in: sessionContext)
        }
        .onChange(of: mediaLibrary?.active) { _, active in
            if active == false {
                mediaLibrary?.close()
                mediaLibrary = nil
            }
        }
        .onChange(of: powerControls?.active) { _, active in
            if active == false { powerControls = nil }
        }
        .onChange(of: session.isATXAvailable) { _, available in
            if !available { powerControls = nil }
        }
        .onChange(of: powerControls?.state) { _, state in
            if state?.enabled == false {
                session.updateATXAvailability(from: state, for: kvmDeviceManager.glkvmClient)
            }
        }
        #if os(macOS)
        .onChange(of: hasViewerOverlay) { _, _ in updateInputCaptureForUIOverlays() }
        .onChange(of: isOCRModeEnabled) { _, _ in
            updateInputCaptureForUIOverlays()
            updateVideoRenderingPause()
        }
        .onChange(of: inputManager.usesExclusiveKeyboard) { _, exclusive in
            if !exclusive && session.isConnected && !isViewOnly {
                isInputCapturePausedForUI = true
                pausedCaptureKeyboardWasEnabled = true
                pausedCaptureMouseWasEnabled = true
            }
            updateInputCaptureForUIOverlays()
        }
        #endif
    }

    #if os(iOS) || os(visionOS)
    private func windowEvents(_ content: some View) -> some View {
        content
            .onChange(of: scenePhase, initial: true) { _, phase in
                #if os(visionOS)
                windowGeometryController.setActive(phase == .active)
                #endif
                if phase != .active {
                    showsKeyboard = false
                    #if os(visionOS)
                    windowGeometryController.isShowingControls = false
                    pendingVirtualModifiers = []
                    nextPinchRightClick = false
                    #endif
                    inputManager.releaseHeldInput()
                }
                #if os(visionOS)
                switch phase {
                case .active:
                    backgroundPauseTask?.cancel()
                    backgroundPauseTask = nil
                case .inactive:
                    if !session.isSuspended && backgroundPauseTask == nil {
                        backgroundPauseTask = Task { @MainActor in
                            try? await Task.sleep(for: Self.visionOSBackgroundPauseDelay, tolerance: .seconds(1))
                            guard !Task.isCancelled, scenePhase != .active, !session.isSuspended else { return }
                            backgroundPauseTask = nil
                            suspendSessionForBackground()
                        }
                    }
                case .background:
                    backgroundPauseTask?.cancel()
                    backgroundPauseTask = nil
                    suspendSessionForBackground()
                @unknown default:
                    break
                }
                #else
                if phase == .background {
                    suspendSessionForBackground()
                }
                #endif
                updateVideoRenderingPause()
            }
            .onDisappear {
                #if os(visionOS)
                backgroundPauseTask?.cancel()
                backgroundPauseTask = nil
                #endif
                powerProfile.setActiveStream(false)
                webRTCManager.setStatsPollingEnabled(false)
            }
            // An in-flight login may install a new client while the app is suspended.
            .onChange(of: session.isSuspended && scenePhase == .active && !isConnecting && !session.isReconnecting) { _, ready in
                guard ready else { return }
                session.isSuspended = false
                session.reconnectToConnectedDevice(resuming: true, context: sessionContext)
            }
            .onChange(of: session.isConnected) { _, connected in
                updateVideoRenderingPause()
                if connected {
                    session.syncKVMStreamerThrottle(powerProfile.shouldThrottleKVM, context: sessionContext)
                } else {
                    #if os(visionOS)
                    nextPinchRightClick = false
                    #endif
                }
            }
            .onChange(of: kvmDeviceManager.glkvmClient.map(ObjectIdentifier.init), initial: true) { _, _ in
                if !session.isSuspended { inputManager.setGLKVMClient(kvmDeviceManager.glkvmClient) }
            }
            .onChange(of: canSendPadInput, initial: true) { _, _ in
                updateInputCaptureForUIOverlays()
            }
    }

    private func suspendSessionForBackground() {
        session.isSuspended = true
        session.clearNoVideoSignalState()
        session.didAutoWakeForCurrentSession = false
        kvmDeviceManager.cancelScan()
        sessionRecovery.stop()
        inputManager.disconnectGLKVMWebSocket()
        webRTCManager.disconnect()
    }

    private func updateVideoRenderingPause() {
        session.isVideoRenderingPaused = scenePhase != .active
        webRTCManager.setVideoRenderingPaused(session.isVideoRenderingPaused)
        powerProfile.setActiveStream(session.isConnected && !session.isVideoRenderingPaused)
    }
    #else
    private func windowEvents(_ content: some View) -> some View {
        content
        .onChange(of: windowRef) { _, newValue in
            isFullscreen = newValue?.styleMask.contains(.fullScreen) ?? false
            isWindowMiniaturized = newValue?.isMiniaturized ?? false
            isAppHidden = NSApp.isHidden
            showFullscreenControls = false
            isHoveringFullscreenToolbar = false
            updateVideoRenderingPause()
            scheduleAutoOpenConnectionsIfReady()
        }
        .onChange(of: session.isConnected) { _, connected in
            updateVideoRenderingPause()
            if connected {
                session.syncKVMStreamerThrottle(powerProfile.shouldThrottleKVM, context: sessionContext)
            }
        }
        .onDisappear {
            session.backgroundPauseTask?.cancel()
            session.backgroundPauseTask = nil
            powerProfile.setActiveStream(false)
            webRTCManager.setStatsPollingEnabled(false)
            session.isVideoRenderingPaused = false
            webRTCManager.setVideoRenderingPaused(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            guard isEventForCurrentWindow(note) else { return }
            updateVideoRenderingPause()
            session.reconcileSessionOnResume(context: sessionContext)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            updateVideoRenderingPause()
            session.reconcileSessionOnResume(context: sessionContext)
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
            session.isSystemSleeping = true
            updateVideoRenderingPause()
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            session.isSystemSleeping = false
            updateVideoRenderingPause()
            session.reconcileSessionOnResume(context: sessionContext)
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
        let shouldPause = !isOCRModeEnabled && (session.isSystemSleeping || isAppHidden || isWindowMiniaturized || occluded)
        session.updateVideoRenderingPause(shouldPause: shouldPause, context: sessionContext)
    }
    #endif

    private struct ThrottlePolicy: Equatable {
        let shouldThrottle: Bool
        let thermalState: ProcessInfo.ThermalState
        let isLowPowerMode: Bool
    }

    private func powerProfileSync(_ content: some View) -> some View {
        let throttlePolicy = ThrottlePolicy(
            shouldThrottle: powerProfile.shouldThrottleKVM,
            thermalState: powerProfile.thermalState,
            isLowPowerMode: powerProfile.isLowPowerModeEnabled
        )
        return content
        .onChange(of: powerProfile.statsPollInterval, initial: true) { _, interval in
            webRTCManager.setStatsPollInterval(interval)
        }
        .onChange(of: powerProfile.prefersLowPowerMouseRate, initial: true) { _, lowPower in
            inputManager.setMouseMoveRate(lowPower: lowPower)
        }
        .onChange(of: throttlePolicy, initial: true) { _, policy in
            session.syncKVMStreamerThrottle(policy.shouldThrottle, context: sessionContext)
        }
    }

    private func sessionCommands(_ content: some View) -> some View {
        powerProfileSync(content)
        .onChange(of: isConnecting ? nil : kvmDeviceManager.openRequest?.id) { _, _ in
            handleOpenRequest()
        }
        .onChange(of: kvmDeviceManager.disconnectRequest?.id) { _, _ in
            handleDisconnectRequest()
        }
        .onChange(of: kvmDeviceManager.connectedDevice?.id, initial: true) { _, _ in
            inputManager.setKeyboardDevice(kvmDeviceManager.connectedDevice)
            if let device = kvmDeviceManager.connectedDevice {
                session.deviceChoice = device
                session.isConnected = true
                session.showingConnections = false
            } else {
                if session.isConnected { showConnections() }
                session.isConnected = false
            }
        }
        .task(id: themeSyncKey) {
            await syncKVMThemeIfNeeded()
        }
        #if os(macOS)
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
        #else
        .onReceive(NotificationCenter.default.publisher(for: .overlookSelectTextToCopy)) { _ in
            if canSelectScreenText { isOCRModeEnabled = true }
        }
        #endif
    }

    private func sessionPresentations(_ content: some View) -> some View {
        content
        .sheet(isPresented: $showingSettings) {
            WebUISettingsPanel(
                isPresented: $showingSettings,
                page: $settingsPage,
                settingsDevice: kvmDeviceManager.connectedDevice ?? selectedDevice,
                selectedDevice: Binding(get: { selectedDevice }, set: { session.deviceChoice = $0 }),
                isConnected: session.isConnected,
                isConnecting: isConnecting,
                isRenderingPaused: session.isVideoRenderingPaused,
                onConnect: switchToDevice,
                onDisconnect: { endSession(showConnectionsOverlay: false) },
                onReconnect: { session.reconnectToConnectedDevice(context: sessionContext) },
                onForgetDevice: forgetSelectedDevice,
                isATXAvailable: session.isATXAvailable,
                onATXStateUpdate: { state, client in
                    session.updateATXAvailability(from: state, for: client)
                }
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
        .sheet(item: $session.passwordPrompt) { prompt in
            PasswordPromptSheet(
                password: $session.pendingPassword,
                twoFactorCode: $session.pendingTwoFactorCode,
                rememberPassword: $session.pendingRememberPassword,
                needsTwoFactorCode: prompt.needsTwoFactorCode,
                message: prompt.message,
                onCancel: {
                    session.passwordPrompt = nil
                    session.pendingPassword = ""
                    session.pendingTwoFactorCode = ""
                },
                onConnect: {
                    connectToDevice(
                        prompt.device,
                        password: session.pendingPassword,
                        twoFactorCode: session.pendingTwoFactorCode,
                        rememberPassword: session.pendingRememberPassword
                    )
                    session.passwordPrompt = nil
                    session.pendingPassword = ""
                    session.pendingTwoFactorCode = ""
                }
            )
            .interactiveDismissDisabled()
        }
        #if os(macOS)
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
        #endif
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
                get: { session.connectionErrorMessage != nil },
                set: { if !$0 { session.connectionErrorMessage = nil } }
            )
        ) {
            Button("OK") {
                session.connectionErrorMessage = nil
            }
        } message: {
            Text(session.connectionErrorMessage ?? "")
        }
        .modifier(CertificateChangeAlert(change: $session.pendingCertificateChange) { change in
            kvmDeviceManager.trustNewCertificate(change.mismatch)
            connectToDevice(
                change.device,
                password: change.password,
                twoFactorCode: change.twoFactorCode,
                rememberPassword: change.rememberPassword
            )
        })
        #if os(macOS)
        .toolbar {
            windowToolbar
        }
        #endif
    }

    #if os(macOS)
    @ToolbarContentBuilder
    private var windowToolbar: some ToolbarContent {
        if !isFullscreen {
            // AppKit can leave the old, wider item in overflow until the next resize.
            // Recreate it only when crossing a layout breakpoint.
            if #available(macOS 26.0, *) {
                ToolbarItem(id: "viewer.\(toolbarLayout.rawValue)", placement: .automatic) { viewerToolbar }
                    .sharedBackgroundVisibility(.hidden)
            } else {
                ToolbarItem(id: "viewer.\(toolbarLayout.rawValue)", placement: .automatic) { viewerToolbar }
            }
        }
    }

    private var isPopoverOpenInToolbar: Bool {
        session.showingConnections || showingAudio
    }
    #endif

    private var canTypeRemotePassword: Bool {
        guard session.isConnected,
              !isConnecting,
              !session.isReconnecting,
              sessionRecovery.phase != .attempting,
              !inputManager.isViewOnly,
              !isOCRModeEnabled,
              !inputManager.isPasteInProgress,
              inputManager.pasteErrorMessage == nil,
              let device = kvmDeviceManager.connectedDevice,
              kvmDeviceManager.glkvmClient != nil else {
            return false
        }
        return kvmDeviceManager.hasSavedRemoteLoginPassword(for: device)
    }

    private var viewerToolbar: some View {
        let client = kvmDeviceManager.glkvmClient
        #if os(iOS) || os(visionOS)
        let isFullscreen = false
        #endif
        let bar = ContentControlBar(
            layout: toolbarLayout,
            fullscreen: isFullscreen,
            connected: session.isConnected,
            connecting: isConnecting,
            reconnecting: session.isReconnecting || sessionRecovery.phase == .attempting,
            showingConnections: $session.showingConnections,
            showingAudio: $showingAudio,
            canFit: webRTCManager.videoSize != nil,
            selectingText: isOCRModeEnabled,
            viewOnly: isViewOnly,
            canTypeClipboard: canSelectScreenText && !isOCRModeEnabled && inputManager.canTypeMacClipboard,
            canTypeRemotePassword: canTypeRemotePassword,
            canCopyScreenText: canSelectScreenText,
            shortcuts: inputManager.remoteKeyboardShortcuts,
            microphoneOn: webRTCManager.micEnabled,
            canOpenDeviceTools: kvmDeviceManager.connectedDevice != nil && kvmDeviceManager.glkvmClient != nil
                && !session.isReconnecting && !isViewOnly && !showingSettings && !session.showingConnections,
            showsPowerControls: session.isATXAvailable,
            connectionsPopoverContent: { ConnectionSelector(onSelect: switchToDevice) },
            audioPopoverContent: { audioPopoverContent }
        ) { action in
            switch action {
            case .devices:
                if session.showingConnections { session.showingConnections = false }
                else { showConnections() }
            #if os(macOS)
            case .fit: fitWindowToGuest()
            #else
            case .keyboard: showsKeyboard.toggle()
            #if os(visionOS)
            case .nextPinchRightClick:
                guard canSendPadInput else {
                    nextPinchRightClick = false
                    return
                }
                nextPinchRightClick.toggle()
            #endif
            #endif
            case .clean: isCleanView = true
            case .typeClipboard:
                guard let client, canSelectScreenText, !isOCRModeEnabled else { return }
                #if os(macOS)
                if let window = windowRef { inputManager.typeMacClipboard(in: window, to: client) }
                #else
                inputManager.typeClipboard(to: client)
                #endif
            case .typeRemotePassword:
                typeSavedRemoteLoginPassword()
            case .copyText:
                if canSelectScreenText { isOCRModeEnabled.toggle() }
            case .viewOnly: setViewOnly(!isViewOnly)
            case .audio:
                session.showingConnections = false
                showingAudio.toggle()
            case .media: openMediaLibrary()
            case .power: openPowerControls()
            case .settings: openSettings()
            }
        }
        #if os(visionOS)
        return bar.visionControls(nextPinchRightClick: nextPinchRightClick) { text in
            guard let client, canSelectScreenText, !isOCRModeEnabled else { return }
            inputManager.typeClipboard(to: client) { text }
        }
        #else
        return bar
        #endif
    }

    @ViewBuilder
    private var audioPopoverContent: some View {
        if let device = kvmDeviceManager.connectedDevice {
            QuickAudioPanel(manager: webRTCManager, device: device)
        }
    }

    #if os(macOS)
    private var fullscreenToolbar: some View {
        // Keep the reveal area and buttons in one hover region so moving onto a button
        // does not dismiss the bar. The rest of the video still receives pointer input.
        VStack(spacing: 0) {
            Color.clear.frame(height: 28)
            if showFullscreenControls || isPopoverOpenInToolbar {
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
            isHoveringFullscreenToolbar = hovering
            fullscreenHoverTask?.cancel()
            if hovering {
                fullscreenHoverTask = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    guard !Task.isCancelled, isFullscreen else { return }
                    withAnimation(.easeOut(duration: 0.15)) { showFullscreenControls = true }
                }
            } else if !isPopoverOpenInToolbar {
                withAnimation(.easeOut(duration: 0.15)) { showFullscreenControls = false }
            }
        }
        .onChange(of: isPopoverOpenInToolbar) { _, open in
            if !open && !isHoveringFullscreenToolbar {
                withAnimation(.easeOut(duration: 0.15)) { showFullscreenControls = false }
            }
        }
        .onDisappear {
            isHoveringFullscreenToolbar = false
            fullscreenHoverTask?.cancel()
            showFullscreenControls = false
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }
    #endif

    private func showConnections() {
        showingAudio = false
        if kvmDeviceManager.savedDevices.isEmpty {
            settingsPage = .connections
            openSettings()
        } else {
            session.showingConnections = true
        }
    }

    private func openSettings() {
        guard !hasPresentedSheetOrAlert,
              powerControls == nil, mediaLibrary == nil, !isConnecting else { return }
        session.showingConnections = false
        showingAudio = false
        showingSettings = true
    }

    private func openMediaLibrary() {
        let manager = kvmDeviceManager
        let input = inputManager
        guard !input.isViewOnly, !session.isReconnecting, let device = manager.connectedDevice,
              let client = manager.glkvmClient, powerControls == nil, mediaLibrary == nil else { return }
        let deviceID = device.id
        #if os(macOS)
        input.releaseExclusiveControl()
        #else
        input.releaseHeldInput()
        #endif
        mediaLibrary = MediaLibrary(target: device.displayName, client: client) {
            manager.connectedDevice?.id == deviceID && manager.glkvmClient === client && !input.isViewOnly
        }
    }

    private func openPowerControls() {
        let manager = kvmDeviceManager
        let input = inputManager
        guard session.isATXAvailable, !input.isViewOnly, !session.isReconnecting, let device = manager.connectedDevice,
              let client = manager.glkvmClient else { return }
        let deviceID = device.id
        #if os(macOS)
        input.releaseExclusiveControl()
        #else
        input.releaseHeldInput()
        #endif
        powerControls = ATXPower(
            target: "\(device.displayName) (\(device.connectionString))",
            read: { try await client.getAtxState() },
            press: { try await client.performATXAction($0) },
            isCurrent: {
                manager.connectedDevice?.id == deviceID && manager.glkvmClient === client && !input.isViewOnly
            }
        )
    }

    #if os(macOS)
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
        guard session.isConnected else { return nil }
        return Binding(get: { inputManager.isViewOnly }, set: { setViewOnly($0) })
    }
    #endif

    /// The view-only gate lives in the shared InputManager.
    private var isViewOnly: Bool {
        inputManager.isViewOnly
    }

    private func connectToDevice(
        _ device: KVMDevice,
        password: String? = nil,
        twoFactorCode: String? = nil,
        rememberPassword: Bool? = nil
    ) {
        session.connectToDevice(
            device,
            password: password,
            twoFactorCode: twoFactorCode,
            rememberPassword: rememberPassword,
            context: sessionContext,
            onHideOverlaysForMobile: { showingSettings = false }
        )
    }

    private func endSession(showConnectionsOverlay: Bool = true) {
        #if os(visionOS)
        backgroundPauseTask?.cancel()
        backgroundPauseTask = nil
        #endif
        session.endSession(
            showConnectionsOverlay: showConnectionsOverlay,
            context: sessionContext,
            onShowConnections: showConnections,
            onResetMobileUI: {
                isCleanView = false
                showsKeyboard = false
                isOCRModeEnabled = false
                #if os(visionOS)
                pendingVirtualModifiers = []
                nextPinchRightClick = false
                #endif
            }
        )
    }

    private func scheduleAutoOpenConnectionsIfReady() {
        #if os(macOS)
        guard windowRef != nil else { return }
        #endif
        guard session.pendingAutoOpenConnections, !session.didAutoOpenConnections else { return }
        session.didAutoOpenConnections = true
        session.pendingAutoOpenConnections = false
        Task { @MainActor in
            await Task.yield()
            guard !session.isConnected, !isConnecting, !hasViewerOverlay else { return }
            showConnections()
        }
    }

    @discardableResult
    private func handleOpenRequest() -> Bool {
        guard !isConnecting, let target = kvmDeviceManager.takeOpenRequest() else { return false }
        session.passwordPrompt = nil
        session.pendingPassword = ""
        session.pendingTwoFactorCode = ""
        session.pendingCertificateChange = nil
        session.connectionErrorMessage = nil
        #if os(macOS)
        NSApp.activate(ignoringOtherApps: true)
        windowRef?.makeKeyAndOrderFront(nil)
        #endif
        switchToDevice(target)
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
        if session.deviceChoice?.id == device.id { session.deviceChoice = nil }
    }

    private func switchToDevice(_ target: KVMDevice) {
        guard !isConnecting else { return }
        session.deviceChoice = target
        session.showingConnections = false
        showingSettings = false
        if kvmDeviceManager.connectedDevice?.matches(host: target.host, port: target.port) == true { return }
        if session.isConnected || kvmDeviceManager.connectedDevice != nil || session.isReconnecting {
            endSession(showConnectionsOverlay: false)
        }
        connectToDevice(target)
    }

    private func typeSavedRemoteLoginPassword() {
        guard canTypeRemotePassword,
              !hasViewerOverlay,
              let device = kvmDeviceManager.connectedDevice,
              let client = kvmDeviceManager.glkvmClient else { return }
        #if os(macOS)
        guard let window = windowRef ?? NSApp.keyWindow else { return }
        let hasFocus = { @MainActor [weak window] in ExclusiveKeyboard.hasFocus(in: window) }
        #else
        guard let window = webRTCManager.videoView?.window else { return }
        let hasFocus = { @MainActor [weak window] in
            #if os(visionOS)
            window?.isActiveKeyboardWindow == true && canSendPadInput
            #else
            window?.isKeyWindow == true && canSendPadInput && UIApplication.shared.applicationState == .active
            #endif
        }
        #endif
        guard hasFocus() else { return }
        let deviceID = device.id
        let manager = kvmDeviceManager
        let input = inputManager
        let pressReturn = manager.remoteLoginPressReturn(for: device)
        Task { @MainActor in
            guard let password = await manager.savedRemoteLoginPassword(for: device),
                  !password.isEmpty else {
                return
            }
            guard session.isConnected,
                  !isConnecting,
                  !session.isReconnecting,
                  manager.connectedDevice?.id == deviceID,
                  manager.glkvmClient === client,
                  !input.isViewOnly,
                  !isOCRModeEnabled,
                  !hasViewerOverlay,
                  hasFocus() else {
                return
            }
            input.typeRemoteLoginPassword(
                for: device,
                password: password,
                pressReturn: pressReturn,
                client: client,
                stillActive: {
                    MainActor.assumeIsolated {
                        manager.connectedDevice?.id == deviceID &&
                        manager.glkvmClient === client &&
                        !input.isViewOnly &&
                        !isOCRModeEnabled &&
                        !hasViewerOverlay &&
                        hasFocus()
                    }
                }
            )
        }
    }

    private var hasPresentedSheetOrAlert: Bool {
        session.passwordPrompt != nil || isShowingOCRResult ||
            session.connectionErrorMessage != nil || session.pendingCertificateChange != nil
    }

    private var hasViewerOverlay: Bool {
        #if os(visionOS)
        if windowGeometryController.isShowingControls { return true }
        #endif
        return showingAudio || showingSettings || session.showingConnections || hasPresentedSheetOrAlert ||
            mediaLibrary != nil || powerControls != nil || inputManager.pasteErrorMessage != nil
    }

    private var canSelectScreenText: Bool {
        session.isConnected && webRTCManager.isConnected && !isConnecting && !session.isReconnecting &&
            !webRTCManager.isStreamStalled && !hasViewerOverlay
    }

    #if os(macOS)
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

        guard !viewOnly, session.isConnected else { return }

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

        if session.isConnected, !isViewOnly {
            if let wasKeyboard = pausedCaptureKeyboardWasEnabled, wasKeyboard {
                inputManager.startKeyboardCapture()
            }
            if let wasMouse = pausedCaptureMouseWasEnabled, wasMouse {
                inputManager.startMouseCapture()
            }
        }

        pausedCaptureKeyboardWasEnabled = nil
        pausedCaptureMouseWasEnabled = nil
        isInputCapturePausedForUI = false
    }
    #else
    private var canSendPadInput: Bool {
        canSelectScreenText && !session.isSuspended && !session.isVideoRenderingPaused && !isViewOnly &&
            !isOCRModeEnabled && !inputManager.isGLKVMWebSocketLost &&
            !webRTCManager.signalingLost && sessionRecovery.phase == .idle
    }

    private func setViewOnly(_ viewOnly: Bool) {
        #if os(visionOS)
        if viewOnly { nextPinchRightClick = false }
        #endif
        inputManager.setViewOnly(viewOnly)
    }

    private func updateInputCaptureForUIOverlays() {
        if canSendPadInput {
            inputManager.startFullInputCapture()
        } else {
            showsKeyboard = false
            #if os(visionOS)
            pendingVirtualModifiers = []
            nextPinchRightClick = false
            #endif
            inputManager.stopFullInputCapture()
        }
    }
    #endif
}

#if os(visionOS)
struct SpatialVirtualKeyBar: View {
    @Binding var pendingModifiers: UIKeyModifierFlags
    let maxWidth: CGFloat
    let deviceShortcuts: [RemoteShortcutPreset]
    let canSendChord: ([String]) -> Bool
    let onSendKey: (UIKeyboardHIDUsage, UIKeyModifierFlags) -> Void
    let onSendChord: ([String]) -> Void
    let onHide: () -> Void

    private static let modifiers: [(String, String, UIKeyModifierFlags)] = [
        ("Ctrl", "Control", .control),
        ("Alt", "Alt", .alternate),
        ("Cmd", "Command", .command),
        ("Shift", "Shift", .shift),
    ]

    private static let coreKeys: [(String, String?, UIKeyboardHIDUsage)] = [
        ("Esc", "Escape", .keyboardEscape),
        ("Tab", nil, .keyboardTab),
        ("←", "Left Arrow", .keyboardLeftArrow),
        ("↑", "Up Arrow", .keyboardUpArrow),
        ("↓", "Down Arrow", .keyboardDownArrow),
        ("→", "Right Arrow", .keyboardRightArrow),
    ]

    private static let extraKeys: [(title: String, usage: UIKeyboardHIDUsage, hidKeys: [String])] = [
        ("Forward Delete", .keyboardDeleteForward, ["Delete"]),
        ("Insert", .keyboardInsert, ["Insert"]),
        ("Print Screen", .keyboardPrintScreen, ["PrintScreen"]),
        ("Home", .keyboardHome, ["Home"]),
        ("End", .keyboardEnd, ["End"]),
        ("Page Up", .keyboardPageUp, ["PageUp"]),
        ("Page Down", .keyboardPageDown, ["PageDown"]),
        ("Scroll Lock", .keyboardScrollLock, ["ScrollLock"]),
        ("Pause / Break", .keyboardPause, ["Pause"]),
        ("Context Menu", .keyboardApplication, ["ContextMenu"]),
    ]

    private static let functionKeys: [(title: String, usage: UIKeyboardHIDUsage, hidKeys: [String])] = [
        ("F1", .keyboardF1, ["F1"]),
        ("F2", .keyboardF2, ["F2"]),
        ("F3", .keyboardF3, ["F3"]),
        ("F4", .keyboardF4, ["F4"]),
        ("F5", .keyboardF5, ["F5"]),
        ("F6", .keyboardF6, ["F6"]),
        ("F7", .keyboardF7, ["F7"]),
        ("F8", .keyboardF8, ["F8"]),
        ("F9", .keyboardF9, ["F9"]),
        ("F10", .keyboardF10, ["F10"]),
        ("F11", .keyboardF11, ["F11"]),
        ("F12", .keyboardF12, ["F12"]),
    ]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button("Hide", action: onHide)
                    .buttonStyle(.bordered)
                    .accessibilityLabel("Hide Remote Keyboard")

                Divider().frame(height: 22).padding(.horizontal, 2)

                ForEach(Array(Self.modifiers.enumerated()), id: \.offset) { _, item in
                    let isSelected = pendingModifiers.contains(item.2)
                    modifierButton(title: item.0, accessibilityLabel: item.1, isSelected: isSelected) {
                        pendingModifiers.formSymmetricDifference(item.2)
                    }
                }

                Divider().frame(height: 22).padding(.horizontal, 2)

                ForEach(Array(Self.coreKeys.enumerated()), id: \.offset) { _, item in
                    Button(item.0) { send(item.2) }
                        .buttonStyle(.bordered)
                        .accessibilityLabel(item.1 ?? item.0)
                }

                Button("Ctrl+Alt+Del") {
                    pendingModifiers = []
                    onSendKey(.keyboardDeleteForward, [.control, .alternate])
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Control Alt Delete")

                Divider().frame(height: 22).padding(.horizontal, 2)

                Menu("Keys") {
                    ForEach(Self.extraKeys, id: \.title) { item in
                        Button(item.title) { send(item.usage) }
                            .disabled(!canSendChord(item.hidKeys))
                    }
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Keys")

                Menu("F1–F12") {
                    ForEach(Self.functionKeys, id: \.title) { item in
                        Button(item.title) { send(item.usage) }
                            .disabled(!canSendChord(item.hidKeys))
                    }
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Function Keys")

                Menu("Shortcuts") {
                    ForEach(ViewerShortcutBarLayout.mobileShortcutsMenuPresets) { preset in
                        Button(preset.title) { sendChord(preset.keys) }
                            .disabled(!canSendChord(preset.keys))
                    }
                    if !deviceShortcuts.isEmpty {
                        Divider()
                        ForEach(deviceShortcuts) { preset in
                            Button(preset.title) { sendChord(preset.keys) }
                                .disabled(!canSendChord(preset.keys))
                        }
                    }
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Shortcuts")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .controlSize(.small)
        }
        .frame(maxWidth: maxWidth)
    }

    @ViewBuilder
    private func modifierButton(
        title: String,
        accessibilityLabel: String,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        if isSelected {
            Button(title, action: action)
                .buttonStyle(.borderedProminent)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityAddTraits(.isSelected)
        } else {
            Button(title, action: action)
                .buttonStyle(.bordered)
                .accessibilityLabel(accessibilityLabel)
        }
    }

    private func send(_ key: UIKeyboardHIDUsage) {
        let modifiers = pendingModifiers
        pendingModifiers = []
        onSendKey(key, modifiers)
    }

    private func sendChord(_ keys: [String]) {
        pendingModifiers = []
        onSendChord(keys)
    }
}
#endif

#Preview {
    ContentView()
        .environment(WebRTCManager())
        .environment(InputManager())
        .environment(OCRManager())
        .environment(KVMDeviceManager())
        .environment(SessionRecovery())
        .environment(PowerProfile())
}
