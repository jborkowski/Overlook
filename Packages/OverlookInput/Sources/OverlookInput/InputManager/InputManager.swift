import CoreGraphics
import Foundation
import Observation
import OverlookDevice
import OverlookFoundation
import QuartzCore
#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS)
import UIKit
#endif

public extension Notification.Name {
    static let overlookSelectTextToCopy = Notification.Name("overlook.selectTextToCopy")
    /// Posted with the event's window as object when ⌃⌘C is pressed during keyboard capture.
    static let overlookToggleCleanView = Notification.Name("overlook.toggleCleanView")
}

@Observable
@MainActor
public final class InputManager {
    @ObservationIgnored private weak var transport: (any InputTransport)?
    @ObservationIgnored var glkvmClient: GLKVMClient?
    @ObservationIgnored var glkvmWebSocketClient: GLKVMClient.WebSocketClient?
    @ObservationIgnored private var glkvmWebSocketWatchTask: Task<Void, Never>?

    private static let naturalScrollingPreferenceKey = "overlook.naturalScrolling"
    @ObservationIgnored private let scrollingDefaults: UserDefaults
    private var momentumOverride: Bool?
    private var momentumKey: String? {
        shortcutConnection.map { "overlook.momentumScrolling.\($0)" }
    }

    public var usesMomentumScrolling: Bool {
        get { momentumOverride ?? true }
        set {
            guard let momentumKey else { return }
            scrollingDefaults.set(newValue, forKey: momentumKey)
            momentumOverride = newValue
        }
    }

    public var naturalScrollingOverride: Bool? {
        didSet {
            if let naturalScrollingOverride {
                scrollingDefaults.set(naturalScrollingOverride, forKey: Self.naturalScrollingPreferenceKey)
            } else {
                scrollingDefaults.removeObject(forKey: Self.naturalScrollingPreferenceKey)
            }
        }
    }
    public var usesNaturalScrolling: Bool {
        get {
            #if os(macOS)
            // Used only to display the system-controlled state; scroll events carry their actual direction.
            naturalScrollingOverride ?? (UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool ?? true)
            #else
            naturalScrollingOverride ?? true
            #endif
        }
        set { naturalScrollingOverride = newValue }
    }
    #if os(macOS)
    @ObservationIgnored var keyEventMonitor: Any?
    @ObservationIgnored var mouseEventMonitor: Any?
    var exclusiveKeyboard: ExclusiveKeyboard?
    public var keyboardCaptureError: String?
    public var usesExclusiveKeyboard = UserDefaults.standard.object(forKey: "overlook.exclusiveKeyboard") as? Bool ?? true {
        didSet {
            stopFullInputCapture()
            UserDefaults.standard.set(usesExclusiveKeyboard, forKey: "overlook.exclusiveKeyboard")
        }
    }
    public var releaseKey = KeyboardRelease.selected(in: .standard) {
        didSet { UserDefaults.standard.set(releaseKey.rawValue, forKey: KeyboardRelease.preferenceKey) }
    }
    public var hasExclusiveControl: Bool { exclusiveKeyboard != nil }
    @ObservationIgnored var pendingCommandKeyCode: UInt16?
    @ObservationIgnored var activeCommandKeyCode: UInt16?
    @ObservationIgnored var commandKeySentToRemote = false
    #elseif os(iOS) || os(visionOS)
    public var usesExclusiveKeyboard: Bool { false }
    public var hasExclusiveControl: Bool { false }
    @ObservationIgnored var hardwareKeys: Set<UInt16> = []
    @ObservationIgnored var hardwareModifierFlags: KeyboardModifierFlags = []
    @ObservationIgnored var softwareInputQueue: [SoftwareInput] = []

    enum SoftwareInput {
        case text(String, UIKeyModifierFlags)
        case key(String, UIKeyModifierFlags)
    }
    #endif

    public var localKeyboardLayout = LocalKeyboardLayout.selected(in: .standard) {
        didSet { UserDefaults.standard.set(localKeyboardLayout.rawValue, forKey: LocalKeyboardLayout.preferenceKey) }
    }
    @ObservationIgnored private var mouseModeRefreshTask: Task<Void, Never>?

    struct PendingAbsoluteMouseMove {
        let toX: Int
        let toY: Int
    }

    struct PendingRelativeMouseMove {
        var deltaX: Int
        var deltaY: Int
    }

    @ObservationIgnored var pendingAbsoluteMouseMove: PendingAbsoluteMouseMove?
    @ObservationIgnored var pendingRelativeMouseMove: PendingRelativeMouseMove?
    @ObservationIgnored var mouseMoveSenderTask: Task<Void, Never>?
    public static let highMouseMoveSendIntervalNs: UInt64 = 8_333_333
    public static let lowPowerMouseMoveSendIntervalNs: UInt64 = 33_333_333
    public internal(set) var mouseMoveSendIntervalNs: UInt64 = InputManager.highMouseMoveSendIntervalNs

    @ObservationIgnored var suppressedKeyUps: Set<UInt16> = []

    // Keys (in press order), the exact HID key name sent on press, and mouse buttons
    // (with their press position) whose press has been sent to the remote and whose
    // release has not. Used to release them when input can no longer reach us.
    @ObservationIgnored var heldKeyCodes: [UInt16] = []
    @ObservationIgnored var heldRemoteHIDKeys: [UInt16: String] = [:]
    @ObservationIgnored var lastHIDTransition: Task<Void, Never>?
    @ObservationIgnored var heldMouseButtons: [MouseButton: CGPoint] = [:]
    @ObservationIgnored private var notificationObservers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    @ObservationIgnored private var transportWatchToken: UUID?
    @ObservationIgnored private var transportWasStreamReady = false

    @ObservationIgnored var remoteLayoutOverride: String?
    @ObservationIgnored var deviceKeymap: String?
    @ObservationIgnored var pasteTask: Task<Void, Never>?
    @ObservationIgnored var activeTypingTaskID: UUID?
    enum TypingSource { case clipboard, password, softwareKeyboard }
    var typingSource: TypingSource?
    public var isPasteInProgress: Bool { typingSource != nil }
    public var isTypingPassword: Bool { typingSource == .password }

    public var effectiveLocalLayout: KeyboardLayoutKind { localKeyboardLayout.resolvedLayout() }
    var remoteTypingKeymap: String? {
        if let remoteLayoutOverride { return remoteLayoutOverride }
        let local = effectiveLocalLayout
        // Automatic reports QWERTY even for unidentified layouts. Keep the KVM's
        // locale for generated text when there is no more specific local choice.
        if localKeyboardLayout == .automatic, local == .qwertyUS { return deviceKeymap }
        return local.identifier
    }
    public var effectiveRemoteLayout: KeyboardLayoutKind { KeyboardLayoutKind(identifier: remoteTypingKeymap) }
    @ObservationIgnored var clipboardCapture = ClipboardShortcutCapture()
    @ObservationIgnored var shortcutConnection: String?
    /// The device answers a print request only after typing it (about 80 characters per second)
    /// and cancels typing if the request times out, so long pastes are sent in chunks.
    static let pasteChunkLength = 500

    /// Set when the device WebSocket closed on its own, e.g. because kvmd restarted. Keyboard and
    /// mouse input cannot reach the device until the socket is rebuilt.
    public private(set) var isGLKVMWebSocketLost = false
    public var isKeyboardCaptureEnabled = false
    /// View-only gate: while set, keyboard and mouse capture cannot start, so no input
    /// reaches the remote, whichever path tries to start capture.
    public private(set) var isViewOnly = false
    public var isMouseCaptureEnabled = false
    /// Set once when a paste could not be delivered. The paste is never retried automatically.
    public var pasteErrorMessage: String?
    /// Progress of the running paste, `nil` when none is running.
    public internal(set) var pasteProgress: PasteProgress?

    public struct PasteProgress: Equatable, Sendable {
        public let typedCharacters: Int
        public let totalCharacters: Int

        public init(typedCharacters: Int, totalCharacters: Int) {
            self.typedCharacters = typedCharacters
            self.totalCharacters = totalCharacters
        }
    }

    public internal(set) var remoteKeyboardShortcuts = RemoteKeyboardShortcuts.load()

    public enum TransportMode: String, CaseIterable, Sendable {
        case webRTC
        case glkvmWebSocket
    }

    public var transportMode: TransportMode = .glkvmWebSocket
    public internal(set) var isGLKVMAbsoluteMouseMode = true
    public private(set) var isStreamRequested = true

    public init(scrollingDefaults: UserDefaults = .standard) {
        self.scrollingDefaults = scrollingDefaults
        naturalScrollingOverride = scrollingDefaults.object(forKey: Self.naturalScrollingPreferenceKey) as? Bool
        // Key and button releases that happen while another window or app is focused never
        // reach Overlook, so release everything still held on the remote when focus leaves.
        #if os(macOS)
        let releaseNotifications: [Notification.Name] = [
            NSWindow.didResignKeyNotification,
            NSApplication.willResignActiveNotification,
            NSApplication.willTerminateNotification,
            NSMenu.didBeginTrackingNotification,
        ]
        #elseif os(iOS) || os(visionOS)
        let releaseNotifications: [Notification.Name] = [
            UIScene.willDeactivateNotification,
            UIApplication.willResignActiveNotification,
        ]
        #endif
        for name in releaseNotifications {
            let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    _ = self?.releaseHeldInput()
                }
            }
            notificationObservers.append((NotificationCenter.default, token))
        }

        #if os(macOS)
        let workspace = NSWorkspace.shared.notificationCenter
        let sleepNotifications: [Notification.Name] = [
            NSWorkspace.willSleepNotification,
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ]
        for name in sleepNotifications {
            let token = workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.releaseExclusiveControl()
                }
            }
            notificationObservers.append((workspace, token))
        }
        #endif
    }

    public func setup(with transport: any InputTransport) {
        self.transport = transport
        // A lost or restarted stream may swallow releases (the video view is torn down).
        let token = UUID()
        transportWatchToken = token
        transportWasStreamReady = transport.isConnected && !transport.isStreamStalled
        observeTransport(transport, token: token)
    }

    private func observeTransport(_ transport: any InputTransport, token: UUID) {
        let isReady = withObservationTracking {
            let connected = transport.isConnected
            let stalled = transport.isStreamStalled
            return connected && !stalled
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, let transport = self.transport, self.transportWatchToken == token else { return }
                self.observeTransport(transport, token: token)
            }
        }
        if transportWasStreamReady && !isReady {
            releaseHeldInput(preservingPaste: true)
        }
        transportWasStreamReady = isReady
    }

    public func setGLKVMClient(_ client: GLKVMClient?) {
        let isNewClient = client !== glkvmClient
        let isSameDevice = Self.isSameDevice(client, glkvmClient)
        mouseModeRefreshTask?.cancel()
        mouseModeRefreshTask = nil
        glkvmClient = client
        if isNewClient {
            // A paste belongs to the session it was started in.
            cancelPaste()
        }
        if isNewClient, !isSameDevice {
            // Every session starts in Control mode: on disconnect (no client) and on a connect
            // to another device. A new client for the same device, such as a re-login from
            // Reconnect, keeps view-only. Callers start capture after setting the client.
            isViewOnly = false
        }
        if client == nil || !isSameDevice {
            isStreamRequested = true
            deviceKeymap = nil
        }
        isGLKVMAbsoluteMouseMode = true
        pendingAbsoluteMouseMove = nil
        pendingRelativeMouseMove = nil
        if client == nil {
            disconnectGLKVMWebSocket()
            return
        }
        if isNewClient {
            // The socket belongs to the previous client and its session.
            disconnectGLKVMWebSocket()
        }
        Task { [weak self] in
            await self?.reconnectGLKVMWebSocketIfNeeded()
        }
        mouseModeRefreshTask = Task { [weak self, weak client] in
            guard let client else { return }
            do {
                let config = try await client.getSystemConfig()
                await MainActor.run {
                    guard let self, self.glkvmClient === client else { return }
                    self.setGLKVMAbsoluteMouseMode(config.isAbsoluteMouse)
                    self.setDeviceKeymap(config.keymap)
                }
            } catch {
                // Keep the default absolute-mode behavior if settings cannot be loaded.
            }
        }
    }

    public func setKeyboardDevice(_ device: KVMDevice?) {
        let rawKeymap = device?.pasteKeymap?.trimmingCharacters(in: .whitespacesAndNewlines)
        remoteLayoutOverride = (rawKeymap?.isEmpty == false) ? rawKeymap : nil
        let address = device?.connectionString.lowercased()
        if shortcutConnection != address {
            shortcutConnection = address
            momentumOverride = momentumKey.flatMap { scrollingDefaults.object(forKey: $0) as? Bool }
            remoteKeyboardShortcuts = RemoteKeyboardShortcuts.load(for: address)
        }
    }

    public func setDeviceKeymap(_ keymap: String?) {
        let trimmed = keymap?.trimmingCharacters(in: .whitespacesAndNewlines)
        deviceKeymap = (trimmed?.isEmpty == false) ? trimmed : nil
    }

    /// Same host and port, so the new client continues the session with the same device.
    private static func isSameDevice(_ a: GLKVMClient?, _ b: GLKVMClient?) -> Bool {
        guard let a, let b else { return false }
        return a.baseURL.host == b.baseURL.host && a.baseURL.port == b.baseURL.port
    }

    public func setTransportMode(_ mode: TransportMode) {
        if mode != transportMode {
            releaseHeldInput()
        }
        transportMode = mode
        switch mode {
        case .webRTC:
            stopMouseMoveSender()
            disconnectGLKVMWebSocket()
        case .glkvmWebSocket:
            Task { [weak self] in
                await self?.reconnectGLKVMWebSocketIfNeeded()
            }
        }
    }

    public func disconnectGLKVMWebSocket() {
        stopMouseMoveSender()
        let release = releaseHeldInput(preservingPaste: true)
        lastHIDTransition = nil
        let ws = glkvmWebSocketClient
        glkvmWebSocketClient = nil
        glkvmWebSocketWatchTask?.cancel()
        glkvmWebSocketWatchTask = nil
        isGLKVMWebSocketLost = false
        Task {
            await release?.value
            await ws?.disconnect()
        }
    }

    /// Sends a release for every key and mouse button still held on the remote, then
    /// forgets them. If there is no transport anymore, the tracking is only cleared.
    /// The returned task finishes once the releases were handed to the HID WebSocket.
    @discardableResult
    public func releaseHeldInput(preservingPaste: Bool = false) -> Task<Void, Never>? {
        // Only a clipboard print can survive a temporary loss of capture without changing sessions.
        if !preservingPaste || typingSource != .clipboard { cancelPaste() }
        return releaseTrackedInput()
    }

    func releaseTrackedInput() -> Task<Void, Never>? {
        clipboardCapture = ClipboardShortcutCapture()
        #if os(macOS)
        if let keyboard = exclusiveKeyboard {
            keyboard.stop()
            exclusiveKeyboard = nil
            if let monitor = keyEventMonitor { NSEvent.removeMonitor(monitor) }
            keyEventMonitor = nil
            isKeyboardCaptureEnabled = false
            isMouseCaptureEnabled = false
            stopMouseMoveSender()
            clearPendingCommandKey()
        }
        // Command stays pending: if it is still physically held, the next shortcut re-sends it.
        pendingCommandKeyCode = activeCommandKeyCode ?? pendingCommandKeyCode
        activeCommandKeyCode = nil
        commandKeySentToRemote = false
        #elseif os(iOS) || os(visionOS)
        hardwareKeys.removeAll()
        hardwareModifierFlags = []
        #endif
        let keyCodes = Array(heldKeyCodes.reversed())
        let releasedHIDKeys = heldRemoteHIDKeys
        let buttons = heldMouseButtons
        heldKeyCodes.removeAll()
        heldRemoteHIDKeys.removeAll()
        heldMouseButtons.removeAll()
        suppressedKeyUps.removeAll()

        guard !keyCodes.isEmpty || !buttons.isEmpty else { return lastHIDTransition }

        if let ws = glkvmWebSocketClient {
            let buttonNames = buttons.keys.compactMap { glkvmMouseButtonName($0) }
            let keyNames = keyCodes.compactMap { releasedHIDKeys[$0] ?? KeyboardHID.hidName(forKeyCode: $0) }
            return enqueueHIDTransition {
                for button in buttonNames {
                    try? await ws.sendHidMouseButton(button: button, state: false)
                }
                for key in keyNames {
                    try? await ws.sendHidKey(key: key, state: false)
                }
            }
        }

        guard transportMode == .webRTC else { return nil }
        let timestamp = CACurrentMediaTime()
        for (button, position) in buttons {
            sendMouseButtonEvent(
                MouseButtonEvent(button: button, isDown: false, position: position, timestamp: timestamp),
                tracked: false
            )
        }
        for keyCode in keyCodes {
            sendKeyEvent(
                KeyEvent(keyCode: keyCode, isKeyDown: false, modifiers: [], timestamp: timestamp),
                tracked: false, releasedHIDKey: releasedHIDKeys[keyCode]
            )
        }
        return nil
    }

    /// Entering view-only stops capture through the regular stop paths, which release held
    /// keys and buttons. Leaving it only lifts the gate; the caller resumes capture.
    public func setViewOnly(_ viewOnly: Bool) {
        guard isViewOnly != viewOnly else { return }
        isViewOnly = viewOnly
        if viewOnly {
            // No input may reach the remote in view-only mode, including a running paste.
            cancelPaste()
            stopFullInputCapture()
        }
    }

    var canControlVideo: Bool {
        guard let transport else { return false }
        return ExclusiveKeyboard.canControl(
            connected: transport.isConnected, connecting: transport.isConnecting,
            stalled: transport.isStreamStalled, viewOnly: isViewOnly,
            inputReady: !isGLKVMWebSocketLost && (transportMode == .webRTC || glkvmWebSocketClient != nil)
        )
    }

    /// An async send can suspend. Keep key presses, clicks and their final releases
    /// in order, even when focus is lost between a press and its completion.
    @discardableResult
    func enqueueHIDTransition(_ send: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = lastHIDTransition
        let next = Task {
            await previous?.value
            await send()
        }
        lastHIDTransition = next
        return next
    }

    func sendWebRTCInput(type: String, data: [String: JSONValue]) {
        transport?.sendInputEvent(InputEvent(type: type, data: data))
    }

    public func setStreamRequested(_ requested: Bool) async {
        guard isStreamRequested != requested else { return }
        isStreamRequested = requested
        if transportMode == .glkvmWebSocket, glkvmClient != nil {
            await reconnectGLKVMWebSocket()
        }
    }

    /// Replaces the device WebSocket with a new one, even if the current one still looks open.
    public func reconnectGLKVMWebSocket() async {
        disconnectGLKVMWebSocket()
        await reconnectGLKVMWebSocketIfNeeded()
    }

    private func reconnectGLKVMWebSocketIfNeeded() async {
        #if os(iOS) || os(visionOS)
        guard UIApplication.shared.applicationState != .background else { return }
        #endif
        if transportMode != .glkvmWebSocket {
            return
        }
        guard let client = glkvmClient else {
            return
        }

        if glkvmWebSocketClient == nil {
            // Besides carrying input, stream=1 asks the device to keep the streamer running.
            guard let ws = try? client.makeWebSocketClient(stream: isStreamRequested, decodeEvents: false) else { return }
            glkvmWebSocketClient = ws
            isGLKVMWebSocketLost = false
            watchGLKVMWebSocket(ws)
            await ws.connect()
            #if os(iOS) || os(visionOS)
            if glkvmWebSocketClient === ws, UIApplication.shared.applicationState == .background {
                disconnectGLKVMWebSocket()
            }
            #endif
        }
    }

    /// Notices when the device closes the socket or the connection fails.
    private func watchGLKVMWebSocket(_ ws: GLKVMClient.WebSocketClient) {
        glkvmWebSocketWatchTask?.cancel()
        glkvmWebSocketWatchTask = Task { [weak self] in
            for await _ in ws.events {}
            guard !Task.isCancelled, let self, self.glkvmWebSocketClient === ws else { return }
            self.glkvmWebSocketWatchTask = nil
            self.stopMouseMoveSender()
            self.glkvmWebSocketClient = nil
            // Nothing can be released through a closed socket; this only clears the tracking.
            // Preserve HTTP clipboard paste across transient WebSocket drops.
            self.releaseHeldInput(preservingPaste: true)
            self.lastHIDTransition = nil
            self.isGLKVMWebSocketLost = true
        }
    }

    isolated deinit {
        for (center, token) in notificationObservers {
            center.removeObserver(token)
        }
        notificationObservers.removeAll()
        transportWatchToken = nil

        #if os(macOS)
        if let monitor = keyEventMonitor {
            NSEvent.removeMonitor(monitor)
            keyEventMonitor = nil
        }

        if let monitor = mouseEventMonitor {
            NSEvent.removeMonitor(monitor)
            mouseEventMonitor = nil
        }
        #endif

        mouseModeRefreshTask?.cancel()
        mouseModeRefreshTask = nil

        glkvmWebSocketWatchTask?.cancel()
        glkvmWebSocketWatchTask = nil
    }
}

// MARK: - Input Capture Extensions
public extension InputManager {
    func toggleKeyboardCapture() {
        if isKeyboardCaptureEnabled {
            stopKeyboardCapture()
        } else {
            startKeyboardCapture()
        }
    }

    func toggleMouseCapture() {
        if isMouseCaptureEnabled {
            stopMouseCapture()
        } else {
            startMouseCapture()
        }
    }

    func startFullInputCapture() {
        startKeyboardCapture()
        startMouseCapture()
    }

    func stopFullInputCapture() {
        stopKeyboardCapture()
        stopMouseCapture()
    }
}
