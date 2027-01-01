import Foundation
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif
import QuartzCore
import CoreGraphics
import Observation
import SwiftUI

extension Notification.Name {
    static let overlookSelectTextToCopy = Notification.Name("overlook.selectTextToCopy")
    /// Posted with the event's window as object when ⌃⌘C is pressed during keyboard capture.
    static let overlookToggleCleanView = Notification.Name("overlook.toggleCleanView")
}

@Observable
@MainActor
class InputManager {
    @ObservationIgnored private var webRTCManager: WebRTCManager?
    @ObservationIgnored private var glkvmClient: GLKVMClient?
    @ObservationIgnored private var glkvmWebSocketClient: GLKVMClient.WebSocketClient?
    @ObservationIgnored private var glkvmWebSocketWatchTask: Task<Void, Never>?
    #if os(macOS)
    @ObservationIgnored private var keyEventMonitor: Any?
    @ObservationIgnored private var mouseEventMonitor: Any?
    private var exclusiveKeyboard: ExclusiveKeyboard?
    var keyboardCaptureError: String?
    var usesExclusiveKeyboard = UserDefaults.standard.object(forKey: "overlook.exclusiveKeyboard") as? Bool ?? true {
        didSet {
            stopFullInputCapture()
            UserDefaults.standard.set(usesExclusiveKeyboard, forKey: "overlook.exclusiveKeyboard")
        }
    }
    var releaseKey = KeyboardRelease.selected(in: .standard) {
        didSet { UserDefaults.standard.set(releaseKey.rawValue, forKey: KeyboardRelease.preferenceKey) }
    }
    var hasExclusiveControl: Bool { exclusiveKeyboard != nil }
    @ObservationIgnored private var pendingCommandKeyCode: UInt16?
    @ObservationIgnored private var activeCommandKeyCode: UInt16?
    @ObservationIgnored private var commandKeySentToRemote = false
    #elseif os(iOS)
    var usesExclusiveKeyboard: Bool { false }
    var hasExclusiveControl: Bool { false }
    @ObservationIgnored private var hardwareKeys: Set<UInt16> = []
    @ObservationIgnored private var hardwareModifierFlags: KeyboardModifierFlags = []
    @ObservationIgnored private var softwareInputQueue: [SoftwareInput] = []

    private enum SoftwareInput {
        case text(String, UIKeyModifierFlags)
        case key(String, UIKeyModifierFlags)
    }
    #endif
    var localKeyboardLayout = LocalKeyboardLayout.selected(in: .standard) {
        didSet { UserDefaults.standard.set(localKeyboardLayout.rawValue, forKey: LocalKeyboardLayout.preferenceKey) }
    }
    @ObservationIgnored private var mouseModeRefreshTask: Task<Void, Never>?

    private struct PendingAbsoluteMouseMove {
        let toX: Int
        let toY: Int
    }

    private struct PendingRelativeMouseMove {
        var deltaX: Int
        var deltaY: Int
    }

    @ObservationIgnored private var pendingAbsoluteMouseMove: PendingAbsoluteMouseMove?
    @ObservationIgnored private var pendingRelativeMouseMove: PendingRelativeMouseMove?
    @ObservationIgnored private var mouseMoveSenderTask: Task<Void, Never>?
    static let highMouseMoveSendIntervalNs: UInt64 = 8_333_333
    static let lowPowerMouseMoveSendIntervalNs: UInt64 = 16_666_667
    private(set) var mouseMoveSendIntervalNs: UInt64 = InputManager.highMouseMoveSendIntervalNs

    @ObservationIgnored private var suppressedKeyUps: Set<UInt16> = []

    // Keys (in press order), the exact HID key name sent on press, and mouse buttons
    // (with their press position) whose press has been sent to the remote and whose
    // release has not. Used to release them when input can no longer reach us.
    @ObservationIgnored private var heldKeyCodes: [UInt16] = []
    @ObservationIgnored private var heldRemoteHIDKeys: [UInt16: String] = [:]
    @ObservationIgnored private var lastHIDTransition: Task<Void, Never>?
    @ObservationIgnored private var heldMouseButtons: [MouseButton: CGPoint] = [:]
    @ObservationIgnored private var notificationObservers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    @ObservationIgnored private var webRTCWatchToken: UUID?
    @ObservationIgnored private var webRTCWasStreamReady = false

    /// Keyboard layout for typing pasted text on the remote; `nil` uses the device's keymap.
    @ObservationIgnored private var pasteKeymap: String?
    @ObservationIgnored private var deviceKeymap: String?
    @ObservationIgnored private var pasteTask: Task<Void, Never>?
    @ObservationIgnored private var activeTypingTaskID: UUID?
    private enum TypingSource { case clipboard, password, softwareKeyboard }
    private var typingSource: TypingSource?
    var isPasteInProgress: Bool { typingSource != nil }
    var isTypingPassword: Bool { typingSource == .password }

    var effectiveLocalLayout: KeyboardLayoutKind { localKeyboardLayout.resolvedLayout() }
    var effectiveRemoteLayout: KeyboardLayoutKind { KeyboardLayoutKind(identifier: pasteKeymap ?? deviceKeymap) }
    @ObservationIgnored private var clipboardCapture = ClipboardShortcutCapture()
    @ObservationIgnored private var shortcutConnection: String?
    /// The device answers a print request only after typing it (about 80 characters per second)
    /// and cancels typing if the request times out, so long pastes are sent in chunks.
    private static let pasteChunkLength = 500
    
    /// Set when the device WebSocket closed on its own, e.g. because kvmd restarted. Keyboard and
    /// mouse input cannot reach the device until the socket is rebuilt.
    private(set) var isGLKVMWebSocketLost = false
    var isKeyboardCaptureEnabled = false
    /// View-only gate: while set, keyboard and mouse capture cannot start, so no input
    /// reaches the remote, whichever path tries to start capture.
    private(set) var isViewOnly = false
    var isMouseCaptureEnabled = false
    /// Set once when a paste could not be delivered. The paste is never retried automatically.
    var pasteErrorMessage: String?
    /// Progress of the running paste, `nil` when none is running.
    private(set) var pasteProgress: PasteProgress?

    struct PasteProgress: Equatable {
        let typedCharacters: Int
        let totalCharacters: Int
    }
    private(set) var remoteKeyboardShortcuts = RemoteKeyboardShortcuts.load()

    enum TransportMode: String, CaseIterable {
        case webRTC
        case glkvmWebSocket
    }

    var transportMode: TransportMode = .glkvmWebSocket
    private(set) var isGLKVMAbsoluteMouseMode = true
    private(set) var isStreamRequested = true
    
    init() {
        // Key and button releases that happen while another window or app is focused never
        // reach Overlook, so release everything still held on the remote when focus leaves.
        #if os(macOS)
        let releaseNotifications: [Notification.Name] = [
            NSWindow.didResignKeyNotification,
            NSApplication.willResignActiveNotification,
            NSApplication.willTerminateNotification,
            NSMenu.didBeginTrackingNotification,
        ]
        #elseif os(iOS)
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

    func setup(with webRTCManager: WebRTCManager) {
        self.webRTCManager = webRTCManager
        // A lost or restarted stream may swallow releases (the video view is torn down).
        let token = UUID()
        webRTCWatchToken = token
        webRTCWasStreamReady = webRTCManager.isConnected && !webRTCManager.isStreamStalled
        observeWebRTCConnection(webRTCManager, token: token)
    }

    private func observeWebRTCConnection(_ webRTCManager: WebRTCManager, token: UUID) {
        let isReady = withObservationTracking {
            let connected = webRTCManager.isConnected
            let stalled = webRTCManager.isStreamStalled
            return connected && !stalled
        } onChange: { [weak self, weak webRTCManager] in
            Task { @MainActor in
                guard let self, let webRTCManager, self.webRTCWatchToken == token else { return }
                self.observeWebRTCConnection(webRTCManager, token: token)
            }
        }
        if webRTCWasStreamReady && !isReady {
            releaseHeldInput(preservingPaste: true)
        }
        webRTCWasStreamReady = isReady
    }

    func setGLKVMClient(_ client: GLKVMClient?) {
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

    func setKeyboardDevice(_ device: KVMDevice?) {
        let rawKeymap = device?.pasteKeymap?.trimmingCharacters(in: .whitespacesAndNewlines)
        pasteKeymap = (rawKeymap?.isEmpty == false) ? rawKeymap : nil
        let address = device?.connectionString.lowercased()
        if shortcutConnection != address {
            shortcutConnection = address
            remoteKeyboardShortcuts = RemoteKeyboardShortcuts.load(for: address)
        }
    }

    func setDeviceKeymap(_ keymap: String?) {
        let trimmed = keymap?.trimmingCharacters(in: .whitespacesAndNewlines)
        deviceKeymap = (trimmed?.isEmpty == false) ? trimmed : nil
    }

    /// Same host and port, so the new client continues the session with the same device.
    private static func isSameDevice(_ a: GLKVMClient?, _ b: GLKVMClient?) -> Bool {
        guard let a, let b else { return false }
        return a.baseURL.host == b.baseURL.host && a.baseURL.port == b.baseURL.port
    }

    func setGLKVMAbsoluteMouseMode(_ isAbsolute: Bool) {
        guard isGLKVMAbsoluteMouseMode != isAbsolute else { return }
        isGLKVMAbsoluteMouseMode = isAbsolute
        pendingAbsoluteMouseMove = nil
        pendingRelativeMouseMove = nil
    }

    func handleVideoMouseMove(pointInView: CGPoint, deltaInView: CGSize = .zero, viewSize: CGSize, videoSize: CGSize?) {
        guard isMouseCaptureEnabled, !isTypingPassword else { return }
        let normalized = normalizePointInViewToVideo(pointInView: pointInView, viewSize: viewSize, videoSize: videoSize)
        let moveEvent = MouseMoveEvent(position: normalized, delta: deltaInView, timestamp: CACurrentMediaTime())
        if transportMode == .glkvmWebSocket {
            if isGLKVMAbsoluteMouseMode {
                enqueueAbsoluteMouseMoveEvent(moveEvent)
            } else {
                enqueueRelativeMouseMoveEvent(moveEvent)
            }
        } else {
            sendMouseMoveEvent(moveEvent)
        }
    }

    private func enqueueAbsoluteMouseMoveEvent(_ event: MouseMoveEvent) {
        guard isNormalized(event.position) else { return }
        let (toX, toY) = glkvmAbsolutePoint(fromNormalized: event.position)
        pendingAbsoluteMouseMove = PendingAbsoluteMouseMove(toX: toX, toY: toY)
        if mouseMoveSenderTask == nil {
            startMouseMoveSender()
        }
    }

    private func enqueueRelativeMouseMoveEvent(_ event: MouseMoveEvent) {
        let deltaX = Int(event.delta.width.rounded())
        let deltaY = Int(event.delta.height.rounded())
        guard deltaX != 0 || deltaY != 0 else { return }

        if var pending = pendingRelativeMouseMove {
            pending.deltaX += deltaX
            pending.deltaY += deltaY
            pendingRelativeMouseMove = pending
        } else {
            pendingRelativeMouseMove = PendingRelativeMouseMove(deltaX: deltaX, deltaY: deltaY)
        }

        if mouseMoveSenderTask == nil {
            startMouseMoveSender()
        }
    }

    func setMouseMoveRate(lowPower: Bool) {
        mouseMoveSendIntervalNs = lowPower ? Self.lowPowerMouseMoveSendIntervalNs : Self.highMouseMoveSendIntervalNs
    }

    private func startMouseMoveSender() {
        guard mouseMoveSenderTask == nil else { return }

        // Dequeue and go idle in one main-actor turn. A new move can then always
        // see whether it needs to start a sender. The socket runs on its own actor.
        mouseMoveSenderTask = Task(priority: .userInitiated) { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }

                let absoluteMove = self.pendingAbsoluteMouseMove
                let relativeMove = self.pendingRelativeMouseMove
                self.pendingAbsoluteMouseMove = nil
                self.pendingRelativeMouseMove = nil
                let isAbsolute = self.isGLKVMAbsoluteMouseMode
                guard isAbsolute ? absoluteMove != nil : relativeMove != nil else {
                    self.mouseMoveSenderTask = nil
                    return
                }

                if self.transportMode == .glkvmWebSocket, let ws = self.glkvmWebSocketClient {
                    if isAbsolute, let move = absoluteMove {
                        try? await ws.sendHidMouseMove(toX: move.toX, toY: move.toY)
                    } else if let move = relativeMove {
                        await Self.sendRelativeMouseMove(move, through: ws)
                    }
                }

                try? await Task.sleep(nanoseconds: self.mouseMoveSendIntervalNs)
            }
        }
    }

    private func stopMouseMoveSender() {
        pendingAbsoluteMouseMove = nil
        pendingRelativeMouseMove = nil
        mouseMoveSenderTask?.cancel()
        mouseMoveSenderTask = nil
    }

    func handleVideoMouseButton(button: MouseButton, isDown: Bool, pointInView: CGPoint, viewSize: CGSize, videoSize: CGSize?) {
        guard isMouseCaptureEnabled else { return }
        let normalized = normalizePointInViewToVideo(pointInView: pointInView, viewSize: viewSize, videoSize: videoSize)
        let buttonEvent = MouseButtonEvent(button: button, isDown: isDown, position: normalized, timestamp: CACurrentMediaTime())
        sendMouseButtonEvent(buttonEvent)
    }

    func handleVideoMouseScroll(deltaX: CGFloat, deltaY: CGFloat, at pointInView: CGPoint? = nil,
                                viewSize: CGSize = .zero, videoSize: CGSize? = nil) {
        guard isMouseCaptureEnabled, !isTypingPassword else { return }
        let position = pointInView.map {
            normalizePointInViewToVideo(pointInView: $0, viewSize: viewSize, videoSize: videoSize)
        }
        let scrollEvent = MouseScrollEvent(deltaX: deltaX, deltaY: deltaY, timestamp: CACurrentMediaTime())
        sendMouseScrollEvent(scrollEvent, at: position)
    }

    func setTransportMode(_ mode: TransportMode) {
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

    func disconnectGLKVMWebSocket() {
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
    func releaseHeldInput(preservingPaste: Bool = false) -> Task<Void, Never>? {
        // Only a clipboard print can survive a temporary loss of capture without changing sessions.
        if !preservingPaste || typingSource != .clipboard { cancelPaste() }
        return releaseTrackedInput()
    }

    private func releaseTrackedInput() -> Task<Void, Never>? {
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
        #elseif os(iOS)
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

    private func resolvedHIDKeyOnDown(for event: KeyEvent) -> String? {
        guard let physicalKey = KeyboardHID.hidName(forKeyCode: event.keyCode) else { return nil }
        let isShortcutChord = !event.modifiers.intersection([.command, .control, .option]).isEmpty
        if isShortcutChord {
            return physicalKey
        }
        let localLayout: KeyboardLayoutKind
        #if os(iOS)
        if localKeyboardLayout == .automatic, let characters = event.unmodifiedCharacters {
            guard let inferred = KeyboardLayoutMapper.localLayout(forHIDName: physicalKey, unmodifiedCharacters: characters) else {
                return physicalKey
            }
            localLayout = inferred
        } else {
            localLayout = effectiveLocalLayout
        }
        #else
        localLayout = effectiveLocalLayout
        #endif
        return KeyboardLayoutMapper.liveHIDKeyName(
            physicalHIDKey: physicalKey,
            localLayout: localLayout,
            remoteLayout: effectiveRemoteLayout
        )
    }

    /// Records a key press sent to the remote along with its exact HID key name so the
    /// matching release or focus-loss cleanup always emits the identical HID key name.
    @discardableResult
    private func trackKeyDown(_ keyCode: UInt16, hidKey: String?) -> String? {
        if let existing = heldRemoteHIDKeys[keyCode] {
            if !heldKeyCodes.contains(keyCode) {
                heldKeyCodes.append(keyCode)
            }
            return existing
        }
        if !heldKeyCodes.contains(keyCode) {
            heldKeyCodes.append(keyCode)
        }
        if let hidKey {
            heldRemoteHIDKeys[keyCode] = hidKey
        }
        return hidKey
    }

    /// Removes a previously tracked key and returns the exact HID key name that was pressed,
    /// or `nil` if the key press was never forwarded.
    private func releaseTrackedKey(_ keyCode: UInt16) -> (tracked: Bool, hidKey: String?) {
        guard let index = heldKeyCodes.firstIndex(of: keyCode) else { return (false, nil) }
        heldKeyCodes.remove(at: index)
        let hidKey = heldRemoteHIDKeys.removeValue(forKey: keyCode) ?? KeyboardHID.hidName(forKeyCode: keyCode)
        return (true, hidKey)
    }
    
    /// Entering view-only stops capture through the regular stop paths, which release held
    /// keys and buttons. Leaving it only lifts the gate; the caller resumes capture.
    func setViewOnly(_ viewOnly: Bool) {
        guard isViewOnly != viewOnly else { return }
        isViewOnly = viewOnly
        if viewOnly {
            // No input may reach the remote in view-only mode, including a running paste.
            cancelPaste()
            stopFullInputCapture()
        }
    }

    private var canControlVideo: Bool {
        guard let video = webRTCManager else { return false }
        return ExclusiveKeyboard.canControl(
            connected: video.isConnected, connecting: video.isConnecting,
            stalled: video.isStreamStalled, viewOnly: isViewOnly,
            inputReady: !isGLKVMWebSocketLost && (transportMode == .webRTC || glkvmWebSocketClient != nil)
        )
    }

    #if os(macOS)
    /// The first click belongs to Overlook. Nothing reaches the guest until capture succeeds.
    func grabVideoInput(in window: NSWindow) {
        guard usesExclusiveKeyboard, !hasExclusiveControl, canControlVideo else { return }
        let keyboard = ExclusiveKeyboard(window: window, receive: { [weak self] event in
            self?.handleExclusiveKey(event)
        }, release: { [weak self] in
            self?.releaseExclusiveControl()
        })
        guard keyboard.hasFocus else { return }
        guard keyboard.start() else {
            keyboardCaptureError = "Allow Overlook in System Settings → Privacy & Security → Accessibility, then click the video again. You can also turn off exclusive capture in Keyboard settings."
            return
        }
        exclusiveKeyboard = keyboard
        startFullInputCapture()
    }

    func releaseExclusiveControl(preservingPaste: Bool = false) {
        if hasExclusiveControl { releaseHeldInput(preservingPaste: preservingPaste) }
    }

    /// Handle the viewer's clipboard and release shortcuts before forwarding guest input.
    private func handleExclusiveKey(_ event: NSEvent) {
        guard hasExclusiveControl else { return }
        guard canControlVideo else {
            releaseExclusiveControl()
            return
        }
        let code = event.keyCode
        if handleClipboardShortcut(event, in: NSApp.keyWindow) { return }
        switch releaseKey.action(type: event.type, keyCode: code, flags: event.modifierFlags,
                                 wasHeld: heldKeyCodes.contains(code)) {
        case .release:
            releaseExclusiveControl()
        case .send(let pressed):
            if event.type == .keyDown {
                resumePasteModifiers(flags: event.modifierFlags, timestamp: event.timestamp)
            }
            sendKeyEvent(KeyEvent(keyCode: code, isKeyDown: pressed,
                                  modifiers: event.modifierFlags, timestamp: event.timestamp))
        case .ignore:
            break
        }
    }

    private func handleClipboardShortcut(_ event: NSEvent, in window: NSWindow?) -> Bool {
        if isTypingPassword, KeyboardHID.hidName(forKeyCode: event.keyCode) != "Escape" {
            if event.type == .keyUp || event.type == .flagsChanged {
                sendKeyEvent(KeyEvent(keyCode: event.keyCode, isKeyDown: false, modifiers: event.modifierFlags,
                                      timestamp: event.timestamp))
            }
            return true
        }
        switch clipboardCapture.action(type: event.type, keyCode: event.keyCode, flags: event.modifierFlags,
                                       isRepeat: event.type == .keyDown && event.isARepeat,
                                       held: heldKeyCodes, shortcuts: remoteKeyboardShortcuts,
                                       isPasting: isPasteInProgress) {
        case .cancelPaste:
            cancelPaste()
        case .paste(let releases):
            if commandKeySentToRemote { clearPendingCommandKey() }
            for code in releases {
                sendKeyEvent(KeyEvent(keyCode: code, isKeyDown: false, modifiers: [], timestamp: event.timestamp))
            }
            if let window { pasteClipboardToRemote(in: window, requiresCapture: true) }
        case .selectText:
            if let window {
                releaseHeldInput()
                NotificationCenter.default.post(name: .overlookSelectTextToCopy, object: window)
            }
        case .consume: break
        case .forward: return false
        }
        return true
    }

    #endif

    private func resumePasteModifiers(flags: KeyboardModifierFlags, timestamp: TimeInterval) {
        for code in clipboardCapture.resumeModifiers(flags: flags) {
            sendKeyEvent(KeyEvent(keyCode: code, isKeyDown: true, modifiers: flags, timestamp: timestamp))
            #if os(macOS)
            if !hasExclusiveControl, KeyboardHID.modifier(forKeyCode: code) == .command {
                activeCommandKeyCode = code
                commandKeySentToRemote = true
                pendingCommandKeyCode = nil
            }
            #endif
        }
    }

    func startKeyboardCapture() {
        guard !isViewOnly, !usesExclusiveKeyboard || hasExclusiveControl else { return }
        isKeyboardCaptureEnabled = true
        #if os(macOS)
        guard keyEventMonitor == nil else { return }

        keyEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            if let keyboard = self.exclusiveKeyboard {
                guard keyboard.hasFocus, self.canControlVideo else {
                    self.releaseExclusiveControl()
                    return event
                }
                self.handleExclusiveKey(event)
                return nil
            }
            // Decide before handling: a local shortcut such as ⌘⇧M stops capture while it
            // handles its own event, which must still be consumed and not reach the menu.
            let wasCapturing = self.isKeyboardCaptureEnabled
            self.handleKeyEvent(event)
            return wasCapturing ? nil : event
        }
        #endif
    }

    func stopKeyboardCapture() {
        isKeyboardCaptureEnabled = false
        releaseHeldInput()
        #if os(macOS)
        if let monitor = keyEventMonitor {
            NSEvent.removeMonitor(monitor)
            keyEventMonitor = nil
        }
        #endif
    }

    func startMouseCapture() {
        guard !isViewOnly, !usesExclusiveKeyboard || hasExclusiveControl else { return }
        isMouseCaptureEnabled = true
    }

    func stopMouseCapture() {
        isMouseCaptureEnabled = false
        releaseHeldInput()
        #if os(macOS)
        if let monitor = mouseEventMonitor {
            NSEvent.removeMonitor(monitor)
            mouseEventMonitor = nil
        }
        #endif
    }

    #if os(macOS)
    private func handleKeyEvent(_ event: NSEvent) {
        guard isKeyboardCaptureEnabled else { return }
        if handleClipboardShortcut(event, in: event.window ?? NSApp.keyWindow) { return }

        switch event.type {
        case .keyDown, .keyUp:
            let keyCode = event.keyCode
            let isKeyDown = event.type == .keyDown
            let modifiers = event.modifierFlags

            if !isKeyDown, suppressedKeyUps.contains(keyCode) {
                suppressedKeyUps.remove(keyCode)
                // Still forward the release if an earlier press of this key reached the remote.
                if !heldKeyCodes.contains(keyCode) {
                    return
                }
            }

            // Auto-repeat of a key whose press was handled locally stays local. A new press
            // means an earlier local release was missed, so its release is forwarded again.
            if isKeyDown, suppressedKeyUps.contains(keyCode) {
                if event.isARepeat {
                    return
                }
                suppressedKeyUps.remove(keyCode)
            }

            // ⌘⇧M during capture always enters view-only mode, so the gate closes here
            // directly; leaving it goes through the View menu, where capture is off. It is
            // matched before the remote keyboard actions, so none of them can shadow it.
            if isKeyDown, isViewOnlyShortcut(event) {
                // Holding the shortcut must not flip the mode back and forth.
                guard !event.isARepeat else { return }
                // Capture stops before the key-up arrives, so the key-up is not suppressed.
                // Modifiers already forwarded are released with the other held keys.
                prepareForLocalCommandShortcut()
                setViewOnly(true)
                return
            }

            if isKeyDown, !event.isARepeat,
               let action = remoteKeyboardShortcuts.action(forKeyCode: keyCode, modifiers: modifiers),
               !action.isClipboardAction, isRemoteKeyboardActionAvailable(action) {
                suppressedKeyUps.insert(keyCode)
                performRemoteKeyboardAction(action)
                return
            }

            if isKeyDown, keyCode == 8,
               modifiers.intersection([.command, .shift, .option, .control]) == [.command, .control] {
                prepareForLocalCommandShortcut()
                suppressedKeyUps.insert(keyCode)
                NotificationCenter.default.post(name: .overlookToggleCleanView, object: event.window)
                return
            }

            if isKeyDown { resumePasteModifiers(flags: modifiers, timestamp: event.timestamp) }
            if isKeyDown, modifiers.contains(.command) {
                if let pending = pendingCommandKeyCode,
                   commandKeySentToRemote == false,
                   transportMode == .glkvmWebSocket,
                   let ws = glkvmWebSocketClient,
                   let metaKey = KeyboardHID.hidName(forKeyCode: pending),
                   let keyName = KeyboardHID.hidName(forKeyCode: keyCode) {
                    activeCommandKeyCode = pending
                    pendingCommandKeyCode = nil
                    commandKeySentToRemote = true
                    trackKeyDown(pending, hidKey: metaKey)
                    trackKeyDown(keyCode, hidKey: keyName)

                    enqueueHIDTransition {
                        try? await ws.sendHidKey(key: metaKey, state: true)
                        try? await ws.sendHidKey(key: keyName, state: true)
                    }
                    return
                }

                flushPendingCommandKeyIfNeeded(timestamp: event.timestamp, modifiers: modifiers)
            }

            let keyEvent = KeyEvent(
                keyCode: keyCode,
                isKeyDown: isKeyDown,
                modifiers: modifiers,
                timestamp: event.timestamp
            )

            sendKeyEvent(keyEvent)

        case .flagsChanged:
            let keyCode = event.keyCode
            guard let keyName = KeyboardHID.hidName(forKeyCode: keyCode) else { return }

            let flags = event.modifierFlags
            let isDown: Bool
            switch keyName {
            case "ShiftLeft", "ShiftRight":
                isDown = flags.contains(.shift)
            case "ControlLeft", "ControlRight":
                isDown = flags.contains(.control)
            case "AltLeft", "AltRight":
                isDown = flags.contains(.option)
            case "MetaLeft", "MetaRight":
                isDown = flags.contains(.command)
                if isDown {
                    pendingCommandKeyCode = keyCode
                    activeCommandKeyCode = nil
                    commandKeySentToRemote = false
                    return
                }

                if commandKeySentToRemote {
                    let keyEvent = KeyEvent(
                        keyCode: activeCommandKeyCode ?? keyCode,
                        isKeyDown: false,
                        modifiers: flags,
                        timestamp: event.timestamp
                    )
                    sendKeyEvent(keyEvent)
                }

                clearPendingCommandKey()
                return
            case "CapsLock":
                isDown = flags.contains(.capsLock)
            default:
                return
            }

            let keyEvent = KeyEvent(
                keyCode: keyCode,
                isKeyDown: isDown,
                modifiers: flags,
                timestamp: event.timestamp
            )
            sendKeyEvent(keyEvent)

        default:
            break
        }
    }

    /// Matches ⌘⇧M by character, like the View Only menu item's key equivalent, so the
    /// same key enters and leaves view-only mode on every keyboard layout. With Command held,
    /// `characters` comes from the ASCII-capable layout for non-Latin input sources.
    private func isViewOnlyShortcut(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift] else {
            return false
        }
        return [event.characters, event.charactersIgnoringModifiers].contains { $0?.lowercased() == "m" }
    }

    private func prepareForLocalCommandShortcut() {
        if commandKeySentToRemote, let code = activeCommandKeyCode {
            sendKeyEvent(KeyEvent(keyCode: code, isKeyDown: false, modifiers: [], timestamp: CACurrentMediaTime()))
        }

        pendingCommandKeyCode = activeCommandKeyCode ?? pendingCommandKeyCode
        activeCommandKeyCode = nil
        commandKeySentToRemote = false
    }

    #elseif os(iOS)
    func handleHardwareKey(_ key: UIKey, isDown: Bool) {
        guard isKeyboardCaptureEnabled, canControlVideo,
              let code = KeyboardHID.keyCode(for: key.keyCode) else { return }
        let flags = key.modifierFlags
        if isTypingPassword, key.keyCode != .keyboardEscape {
            if !isDown {
                sendKeyEvent(KeyEvent(keyCode: code, isKeyDown: false, modifiers: flags,
                                      timestamp: CACurrentMediaTime()))
            }
            return
        }
        hardwareModifierFlags = flags
        let isRepeat: Bool
        if isDown {
            isRepeat = !hardwareKeys.insert(code).inserted
        } else {
            hardwareKeys.remove(code)
            isRepeat = false
        }
        let timestamp = CACurrentMediaTime()

        if RemoteKeyboardShortcut.isModifierKey(code) {
            // UIKit supplies sided down/up events. Do not infer a side from the aggregate flags.
            if !isDown, clipboardCapture.action(event: .flagsChanged, keyCode: code, flags: flags,
                                                isRepeat: false, held: heldKeyCodes,
                                                shortcuts: remoteKeyboardShortcuts) == .consume { return }
            guard !isRepeat else { return }
            sendKeyEvent(KeyEvent(keyCode: code, isKeyDown: isDown, modifiers: flags, timestamp: timestamp))
            return
        }

        if suppressedKeyUps.contains(code) {
            if !isDown { suppressedKeyUps.remove(code) }
            return
        }
        switch clipboardCapture.action(event: isDown ? .keyDown : .keyUp, keyCode: code, flags: flags,
                                       isRepeat: isRepeat, held: heldKeyCodes, shortcuts: remoteKeyboardShortcuts,
                                       isPasting: isPasteInProgress) {
        case .cancelPaste:
            cancelPaste()
            return
        case .paste(let releases):
            for code in releases {
                sendKeyEvent(KeyEvent(keyCode: code, isKeyDown: false, modifiers: [], timestamp: timestamp))
            }
            pasteClipboardToRemote(requiresCapture: true)
            return
        case .selectText:
            performRemoteKeyboardAction(.copyScreenText)
            // Focus may remain on the presses responder until the selection UI appears.
            suppressedKeyUps.insert(code)
            return
        case .consume:
            return
        case .forward:
            break
        }

        if isDown, !isRepeat,
           let action = remoteKeyboardShortcuts.action(forKeyCode: code, modifiers: flags),
           !action.isClipboardAction, isRemoteKeyboardActionAvailable(action) {
            suppressedKeyUps.insert(code)
            performRemoteKeyboardAction(action)
            return
        }
        if isDown { resumePasteModifiers(flags: flags, timestamp: timestamp) }
        var event = KeyEvent(keyCode: code, isKeyDown: isDown, modifiers: flags, timestamp: timestamp)
        event.unmodifiedCharacters = key.charactersIgnoringModifiers
        sendKeyEvent(event)
    }

    func handleSoftwareText(_ text: String, modifiers: UIKeyModifierFlags = []) {
        let plainText = Self.plainTextForRemotePaste(text)
        guard !plainText.isEmpty else { return }
        enqueueSoftwareInput(.text(plainText, modifiers))
    }

    func sendSpecialKey(_ key: UIKeyboardHIDUsage, modifiers: UIKeyModifierFlags = []) {
        if key == .keyboardEscape, isPasteInProgress {
            cancelPaste()
            return
        }
        guard let code = KeyboardHID.keyCode(for: key), let name = KeyboardHID.hidName(forKeyCode: code) else { return }
        enqueueSoftwareInput(.key(name, modifiers))
    }

    private func enqueueSoftwareInput(_ input: SoftwareInput) {
        guard isKeyboardCaptureEnabled, canControlVideo, let client = glkvmClient,
              pasteErrorMessage == nil else { return }
        switch typingSource {
        case .softwareKeyboard:
            softwareInputQueue.append(input)
        case nil:
            softwareInputQueue.append(input)
            launchTypingTask(source: .softwareKeyboard) { [weak self] taskID in
                guard let self else { return }
                let stillActive: @MainActor @Sendable () -> Bool = { [weak self] in
                    guard let self else { return false }
                    return self.activeTypingTaskID == taskID && self.glkvmClient === client &&
                        self.isKeyboardCaptureEnabled && self.canControlVideo
                }
                while !Task.isCancelled, stillActive(), !self.softwareInputQueue.isEmpty {
                    let input = self.softwareInputQueue.removeFirst()
                    let releases = self.releaseTrackedInput()
                    await releases?.value
                    guard stillActive() else { return }
                    switch input {
                    case .key(let name, let modifiers):
                        await self.sendSoftwareStrokes([HIDKeyStroke(key: name, shift: false)],
                                                       modifiers: modifiers, stillActive: stillActive)
                    case .text(let text, let modifiers):
                        let isShortcut = !modifiers.intersection([.control, .alternate, .command]).isEmpty
                        let layout = isShortcut ? .qwertyUS : self.effectiveRemoteLayout
                        if let strokes = KeyboardLayoutMapper.hidStrokes(for: text, layout: layout) {
                            await self.sendSoftwareStrokes(strokes, modifiers: modifiers, stillActive: stillActive)
                        } else if !isShortcut && !modifiers.contains(.shift) {
                            await self.typePastedText(text, client: client, keymap: self.pasteKeymap, releases: nil,
                                                      stillActive: stillActive, fromClipboard: false)
                            if self.pasteErrorMessage != nil { return }
                        }
                    }
                }
            }
        case .clipboard, .password:
            return
        }
    }

    private func sendSoftwareStrokes(_ strokes: [HIDKeyStroke], modifiers: UIKeyModifierFlags,
                                     stillActive: @escaping @MainActor () -> Bool) async {
        let modifierKeys: [(UIKeyModifierFlags, String)] = [
            (.control, "ControlLeft"), (.alternate, "AltLeft"), (.command, "MetaLeft"), (.shift, "ShiftLeft"),
        ]
        func chord(for stroke: HIDKeyStroke) -> [(UIKeyModifierFlags, String)] {
            let flags = stroke.shift ? modifiers.union(.shift) : modifiers
            return modifierKeys.filter { flags.contains($0.0) && $0.1 != stroke.key } + [(UIKeyModifierFlags(), stroke.key)]
        }
        if transportMode == .glkvmWebSocket, let ws = glkvmWebSocketClient {
            let transition = enqueueHIDTransition { [weak self] in
                for stroke in strokes {
                    var pressed: [String] = []
                    for (_, key) in chord(for: stroke) {
                        guard stillActive(), self?.glkvmWebSocketClient === ws else { break }
                        pressed.append(key)
                        do {
                            try await ws.sendHidKey(key: key, state: true)
                        } catch {
                            break
                        }
                    }
                    for key in pressed.reversed() {
                        try? await ws.sendHidKey(key: key, state: false)
                    }
                    guard stillActive() else { return }
                }
            }
            await transition.value
        } else if transportMode == .webRTC {
            let timestamp = CACurrentMediaTime()
            for stroke in strokes {
                guard stillActive() else { return }
                let keys = chord(for: stroke)
                var flags: UIKeyModifierFlags = []
                for (modifier, key) in keys {
                    flags.formUnion(modifier)
                    if let code = KeyboardHID.macKeyCode(forHIDName: key) {
                        sendWebRTCKey(code: code, isDown: true, modifiers: flags, timestamp: timestamp)
                    }
                }
                for (modifier, key) in keys.reversed() {
                    flags.subtract(modifier)
                    if let code = KeyboardHID.macKeyCode(forHIDName: key) {
                        sendWebRTCKey(code: code, isDown: false, modifiers: flags, timestamp: timestamp)
                    }
                }
            }
        }
    }
    #endif

    func shortcuts(for connection: String?) -> RemoteKeyboardShortcuts {
        if shortcutConnection == connection?.lowercased() { return remoteKeyboardShortcuts }
        return RemoteKeyboardShortcuts.load(for: connection)
    }

    @discardableResult
    func setRemoteKeyboardShortcut(_ shortcut: RemoteKeyboardShortcut?, for action: RemoteKeyboardAction,
                                   connection: String?) -> String? {
        if let error = RemoteKeyboardShortcuts.save(shortcut, for: action, connection: connection) { return error }
        remoteKeyboardShortcuts = RemoteKeyboardShortcuts.load(for: shortcutConnection)
        return nil
    }

    /// Key actions are sent over the GLKVM HID WebSocket only; with the WebRTC transport their
    /// shortcuts are not matched and the keys are forwarded as usual. Paste works with both.
    func isRemoteKeyboardActionAvailable(_ action: RemoteKeyboardAction) -> Bool {
        action.remoteKeys.isEmpty || transportMode == .glkvmWebSocket
    }

    #if os(macOS)
    private static let shiftControlOptionKeyCodes: Set<UInt16> = [56, 60, 59, 62, 58, 61]
    #endif

    func performRemoteKeyboardAction(_ action: RemoteKeyboardAction) {
        guard !isTypingPassword else { return }
        #if os(macOS)
        // The shortcut's modifiers may already be held on the remote (Command first, then the
        // others in reverse press order). Release them before the action, so that the remote
        // only receives the action itself and their later local release is not sent again.
        var heldModifiers: [UInt16] = []
        if commandKeySentToRemote, let code = activeCommandKeyCode {
            heldModifiers.append(code)
        }
        heldModifiers += heldKeyCodes.filter { Self.shiftControlOptionKeyCodes.contains($0) }.reversed()
        pendingCommandKeyCode = activeCommandKeyCode ?? pendingCommandKeyCode
        activeCommandKeyCode = nil
        commandKeySentToRemote = false

        if transportMode == .glkvmWebSocket, let ws = glkvmWebSocketClient {
            // Update the tracking now and send the releases and the action from one task, so
            // that their order on the WebSocket is fixed.
            let releases = heldModifiers.compactMap { releaseTrackedKey($0).hidKey }
            sendHIDChord(action.remoteKeys, releasing: releases, through: ws)
        } else {
            let timestamp = CACurrentMediaTime()
            for keyCode in heldModifiers {
                sendKeyEvent(KeyEvent(keyCode: keyCode, isKeyDown: false, modifiers: [], timestamp: timestamp))
            }
        }
        #elseif os(iOS)
        guard canControlVideo, isRemoteKeyboardActionAvailable(action) else { return }
        switch action {
        case .paste:
            guard let client = glkvmClient else { return }
            typeClipboard(to: client)
        case .copyScreenText:
            releaseHeldInput()
            NotificationCenter.default.post(name: .overlookSelectTextToCopy, object: nil)
        case .insert, .ctrlAltDelete:
            guard let ws = glkvmWebSocketClient else { return }
            let modifiers = clipboardCapture.suspendModifiers(held: heldKeyCodes)
            let releases = modifiers.compactMap { releaseTrackedKey($0).hidKey }
            sendHIDChord(action.remoteKeys, releasing: releases, through: ws)
        }
        #endif
    }

    private func sendHIDChord(_ keys: [String], releasing releases: [String] = [], through ws: GLKVMClient.WebSocketClient) {
        #if os(iOS)
        let canSend = { [weak self] in self?.canControlVideo == true && self?.isTypingPassword == false && self?.glkvmWebSocketClient === ws }
        #else
        let canSend = { true }
        #endif
        enqueueHIDTransition {
            for key in releases {
                try? await ws.sendHidKey(key: key, state: false)
            }
            guard canSend() else { return }
            // Press the keys as one combination and release all of them, even if a press failed.
            var pressed: [String] = []
            for key in keys {
                guard canSend() else { break }
                pressed.append(key)
                try? await ws.sendHidKey(key: key, state: true)
            }
            for key in pressed.reversed() {
                try? await ws.sendHidKey(key: key, state: false)
            }
        }
    }

    #if os(macOS)
    private func clearPendingCommandKey() {
        pendingCommandKeyCode = nil
        activeCommandKeyCode = nil
        commandKeySentToRemote = false
    }

    private func flushPendingCommandKeyIfNeeded(timestamp: TimeInterval, modifiers: KeyboardModifierFlags) {
        guard let pendingCommandKeyCode, commandKeySentToRemote == false else { return }
        activeCommandKeyCode = pendingCommandKeyCode
        self.pendingCommandKeyCode = nil
        commandKeySentToRemote = true

        let keyEvent = KeyEvent(
            keyCode: activeCommandKeyCode ?? pendingCommandKeyCode,
            isKeyDown: true,
            modifiers: modifiers,
            timestamp: timestamp
        )
        sendKeyEvent(keyEvent)
    }

    #endif

    var canTypeMacClipboard: Bool {
        canControlVideo && glkvmClient != nil && !isPasteInProgress && pasteErrorMessage == nil
    }

    #if os(macOS)
    func typeMacClipboard(in window: NSWindow, to client: GLKVMClient) {
        guard glkvmClient === client, canTypeMacClipboard, ExclusiveKeyboard.hasFocus(in: window) else { return }
        releaseHeldInput()
        pasteClipboardToRemote(in: window, requiresCapture: false)
    }

    private func pasteClipboardToRemote(in window: NSWindow, requiresCapture: Bool) {
        guard canTypeMacClipboard, let client = glkvmClient else { return }
        let releases = lastHIDTransition
        let configuredKeymap = pasteKeymap
        startPaste(client: client, keymap: configuredKeymap, releases: releases, readText: {
            NSPasteboard.general.string(forType: .string)
        }, stillActive: { [weak self] in
            guard let self else { return false }
            return self.glkvmClient === client && self.canControlVideo &&
                ExclusiveKeyboard.hasFocus(in: window) && (!requiresCapture || self.isKeyboardCaptureEnabled)
        })
    }

    #elseif os(iOS)
    func typeClipboard(to client: GLKVMClient) {
        guard glkvmClient === client, canTypeMacClipboard else { return }
        releaseHeldInput()
        pasteClipboardToRemote(requiresCapture: false)
    }

    private func pasteClipboardToRemote(requiresCapture: Bool) {
        guard canTypeMacClipboard, let client = glkvmClient else { return }
        startPaste(client: client, keymap: pasteKeymap, releases: lastHIDTransition, readText: {
            UIPasteboard.general.string
        }, stillActive: { [weak self] in
            guard let self else { return false }
            return self.glkvmClient === client && self.canControlVideo && (!requiresCapture || self.isKeyboardCaptureEnabled)
        })
    }
    #endif

    private static func nonEmptyKeymap(_ keymap: String?) -> String? {
        let trimmed = keymap?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (trimmed?.isEmpty == false) ? trimmed : nil
    }

    @discardableResult
    private func launchTypingTask(source: TypingSource,
                                  _ operation: @escaping @MainActor (UUID) async -> Void) -> Task<Void, Never>? {
        guard pasteTask == nil, !isViewOnly, pasteErrorMessage == nil else { return nil }
        let taskID = UUID()
        activeTypingTaskID = taskID
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeTypingTaskID == taskID {
                    self.clearTypingState()
                }
            }
            await operation(taskID)
        }
        pasteTask = task
        typingSource = source
        return task
    }

    /// Resolves the effective remote keymap, waits for any held shortcut modifiers to release,
    /// and verifies the session is still active before typing starts. Returns `nil` if inactive.
    private func prepareRemoteTyping(
        client: GLKVMClient,
        configuredKeymap: String?,
        releases: Task<Void, Never>?,
        stillActive: @escaping () -> Bool
    ) async throws -> String?? {
        let keymap: String?
        if let explicit = Self.nonEmptyKeymap(configuredKeymap) {
            keymap = explicit
        } else if let devicePasteKeymap = Self.nonEmptyKeymap(pasteKeymap) {
            keymap = devicePasteKeymap
        } else if let cachedDeviceKeymap = Self.nonEmptyKeymap(deviceKeymap) {
            keymap = cachedDeviceKeymap
        } else {
            keymap = try? await client.getSystemConfig().keymap
        }
        try Task.checkCancellation()
        await releases?.value
        try Task.checkCancellation()
        guard !isViewOnly, stillActive() else { return nil }
        return .some(keymap)
    }

    private static func sendHIDStroke(
        _ stroke: HIDKeyStroke,
        pressedKey: inout String?,
        shiftHeld: inout Bool,
        checkPress: @MainActor () throws -> Void = {},
        via sendKey: @MainActor (String, Bool) async throws -> Void
    ) async throws {
        if stroke.shift {
            try checkPress()
            shiftHeld = true
            try await sendKey("ShiftLeft", true)
        }
        try checkPress()
        pressedKey = stroke.key
        try await sendKey(stroke.key, true)
        try await sendKey(stroke.key, false)
        pressedKey = nil
        if stroke.shift {
            try await sendKey("ShiftLeft", false)
            shiftHeld = false
        }
    }

    /// Keep the HTTP request in this task so cancellation also interrupts the active chunk.
    func startPaste(client: GLKVMClient, keymap configuredKeymap: String?, releases: Task<Void, Never>?,
                    readText: @escaping () -> String?, stillActive: @escaping () -> Bool, fromClipboard: Bool = true) {
        launchTypingTask(source: .clipboard) { [weak self] _ in
            // Leave the event tap before reading plain text for this explicit action.
            guard let self, !Task.isCancelled, stillActive(), let text = readText() else { return }
            await self.typePastedText(text, client: client, keymap: configuredKeymap, releases: releases,
                                      stillActive: stillActive, fromClipboard: fromClipboard)
        }
    }

    private func typePastedText(_ text: String, client: GLKVMClient, keymap: String?, releases: Task<Void, Never>?,
                                stillActive: @escaping () -> Bool, fromClipboard: Bool) async {
        let plainText = Self.plainTextForRemotePaste(text)
        let content = fromClipboard ? plainText.trimmingCharacters(in: .whitespacesAndNewlines) : plainText
        guard !content.isEmpty else { return }
        let total = content.count
        pasteProgress = PasteProgress(typedCharacters: 0, totalCharacters: total)
        do {
            guard let effectiveKeymap = try await prepareRemoteTyping(
                client: client, configuredKeymap: keymap, releases: releases, stillActive: stillActive
            ) else { return }
            // Sequential, one request per chunk; the first failure stops the paste.
            // limit 0 disables kvmd's default 1024 character cut-off.
            var typedCharacters = 0
            for chunk in Self.chunksForRemotePaste(content, maxLength: Self.pasteChunkLength) {
                try Task.checkCancellation()
                guard fromClipboard || stillActive() else { return }
                let payload = KeyboardLayoutMapper.hidPrintPayload(for: chunk, remoteKeymap: effectiveKeymap)
                try await client.hidPrint(text: payload.text, keymap: payload.keymap, limit: 0)
                try Task.checkCancellation()
                typedCharacters += chunk.count
                pasteProgress = PasteProgress(typedCharacters: typedCharacters, totalCharacters: total)
            }
        } catch {
            // Deliberately not retried: part of the text may already have been typed remotely.
            guard !Task.isCancelled else { return }
            let source = fromClipboard ? "clipboard text" : "text"
            pasteErrorMessage = "The \(source) could not be sent to the remote computer. Some of it may already have been typed, so it was not retried. Check the connection and the remote keyboard layout in Settings."
        }
        pasteProgress = nil
    }

    func typeRemoteLoginPassword(
        for device: KVMDevice,
        password: String,
        pressReturn: Bool,
        client: GLKVMClient,
        stillActive: @escaping () -> Bool
    ) {
        guard glkvmClient === client, !password.isEmpty,
              pasteTask == nil, !isViewOnly, pasteErrorMessage == nil else {
            return
        }
        let configuredKeymap = Self.nonEmptyKeymap(device.pasteKeymap) ?? pasteKeymap
        let explicitLayout = configuredKeymap.map { KeyboardLayoutKind(identifier: $0) }
        startTypingPassword(
            password,
            layout: explicitLayout,
            pressReturn: pressReturn,
            client: client,
            stillActive: { [weak self] in
                guard let self else { return false }
                return self.glkvmClient === client && stillActive()
            },
            canRelease: { [weak self, weak client] in
                guard let self, let client else { return false }
                return self.glkvmClient === client
            }
        )
    }

    @discardableResult
    func startTypingPassword(
        _ password: String,
        layout: KeyboardLayoutKind?,
        pressReturn: Bool,
        client: GLKVMClient,
        stillActive: @escaping () -> Bool,
        canRelease: @escaping () -> Bool = { true },
        dispatchKey: (@MainActor (String, Bool) async throws -> Void)? = nil
    ) -> Task<Void, Never>? {
        guard !password.isEmpty, pasteTask == nil, !isViewOnly, pasteErrorMessage == nil else {
            return nil
        }
        stopMouseMoveSender()
        let releases = releaseHeldInput(preservingPaste: true)
        let task = launchTypingTask(source: .password) { [weak self] _ in
            guard let self else { return }
            do {
                guard let resolvedKeymap = try await self.prepareRemoteTyping(
                    client: client,
                    configuredKeymap: layout?.identifier,
                    releases: releases,
                    stillActive: stillActive
                ) else {
                    return
                }
                let resolvedLayout = layout ?? KeyboardLayoutKind(identifier: resolvedKeymap)
                guard var strokes = KeyboardLayoutMapper.hidStrokes(for: password, layout: resolvedLayout) else {
                    self.pasteErrorMessage = "The login password contains characters not supported by the \(resolvedLayout.displayName) keyboard layout, so nothing was typed."
                    return
                }
                if pressReturn {
                    strokes.append(HIDKeyStroke(key: "Enter", shift: false))
                }
                let sendKey: @MainActor (String, Bool) async throws -> Void
                if let dispatchKey {
                    sendKey = dispatchKey
                } else if self.transportMode == .glkvmWebSocket,
                          !self.isGLKVMWebSocketLost,
                          let ws = self.glkvmWebSocketClient {
                    sendKey = { key, state in
                        try await ws.sendHidKey(key: key, state: state)
                    }
                } else {
                    sendKey = { key, state in
                        try await client.sendHidKey(key: key, state: state)
                    }
                }

                var pressedKey: String?
                var shiftHeld = false
                do {
                    for stroke in strokes {
                        try Task.checkCancellation()
                        guard !self.isViewOnly, stillActive() else { return }
                        try await Self.sendHIDStroke(stroke, pressedKey: &pressedKey, shiftHeld: &shiftHeld, checkPress: {
                            try Task.checkCancellation()
                            guard !self.isViewOnly, stillActive() else { throw CancellationError() }
                        }, via: sendKey)
                    }
                } catch {
                    let keyToRelease = pressedKey
                    let shouldReleaseShift = shiftHeld
                    if (keyToRelease != nil || shouldReleaseShift), canRelease() {
                        let cleanup = Task { @MainActor in
                            if let keyToRelease {
                                try? await sendKey(keyToRelease, false)
                            }
                            if shouldReleaseShift {
                                try? await sendKey("ShiftLeft", false)
                            }
                        }
                        await cleanup.value
                    }
                    throw error
                }
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                self.pasteErrorMessage = "The login password could not be typed on the remote computer. Some of it may already have been typed, so it was not retried. Check the connection and try again."
            }
        }
        // New HID transitions must wait for this task's key-up cleanup, including after cancellation.
        if let task { lastHIDTransition = task }
        return task
    }

    /// Stops the running paste. Cancelling the request in flight makes the device stop typing;
    /// text already typed stays. Nothing is retried and no error is shown.
    func cancelPaste() {
        pasteTask?.cancel()
        clearTypingState()
    }

    private func clearTypingState() {
        activeTypingTaskID = nil
        pasteTask = nil
        typingSource = nil
        pasteProgress = nil
        #if os(iOS)
        softwareInputQueue.removeAll()
        #endif
    }

    /// Splits text into consecutive chunks of at most `maxLength` characters (grapheme clusters,
    /// so a cluster is never split). Where possible a boundary falls between two non-whitespace
    /// characters, so no chunk starts or ends with a line break or space that could be trimmed.
    private static func chunksForRemotePaste(_ text: String, maxLength: Int) -> [String] {
        var chunks: [String] = []
        var start = text.startIndex
        while start < text.endIndex {
            var end = text.index(start, offsetBy: maxLength, limitedBy: text.endIndex) ?? text.endIndex
            if end < text.endIndex {
                var candidate = end
                while candidate > text.index(after: start) {
                    let before = text[text.index(before: candidate)]
                    if !before.isWhitespace, !text[candidate].isWhitespace {
                        break
                    }
                    candidate = text.index(before: candidate)
                }
                if candidate > text.index(after: start) {
                    end = candidate
                }
            }
            chunks.append(String(text[start..<end]))
            start = end
        }
        return chunks
    }

    /// Plain text with `\n` line breaks and no control characters other than newline and tab.
    private static func plainTextForRemotePaste(_ text: String) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{2028}", with: "\n")
            .replacingOccurrences(of: "\u{2029}", with: "\n")
            .replacingOccurrences(of: "\u{85}", with: "\n")
        var scalars = String.UnicodeScalarView()
        for scalar in normalized.unicodeScalars
        where scalar == "\n" || scalar == "\t" || scalar.properties.generalCategory != .control {
            scalars.append(scalar)
        }
        return String(scalars)
    }
    
    #if os(macOS)
    private func handleMouseEvent(_ event: NSEvent) {
        guard isMouseCaptureEnabled else { return }
        
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp:
            let mouseEvent = MouseButtonEvent(
                button: event.type == .leftMouseDown || event.type == .leftMouseUp ? .left : .right,
                isDown: event.type == .leftMouseDown || event.type == .rightMouseDown,
                position: CGPoint(x: event.locationInWindow.x, y: event.locationInWindow.y),
                timestamp: event.timestamp
            )
            sendMouseButtonEvent(mouseEvent)
            
        case .mouseMoved:
            let mouseEvent = MouseMoveEvent(
                position: CGPoint(x: event.locationInWindow.x, y: event.locationInWindow.y),
                delta: CGSize(width: event.deltaX, height: -event.deltaY),
                timestamp: event.timestamp
            )
            sendMouseMoveEvent(mouseEvent)
            
        case .scrollWheel:
            let scrollEvent = MouseScrollEvent(
                deltaX: event.scrollingDeltaX,
                deltaY: event.scrollingDeltaY,
                timestamp: event.timestamp
            )
            sendMouseScrollEvent(scrollEvent)
            
        default:
            break
        }
    }
    
    #endif

    func sendClick(at location: CGPoint, in geometry: GeometryProxy, videoSize: CGSize? = nil) {
        let normalizedPosition = normalizePointInViewToVideo(
            pointInView: location,
            viewSize: geometry.size,
            videoSize: videoSize
        )
        
        let clickEvent = MouseButtonEvent(
            button: .left,
            isDown: true,
            position: normalizedPosition,
            timestamp: CACurrentMediaTime()
        )
        
        sendMouseButtonEvent(clickEvent)
        
        // Send release event after a short delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            let releaseEvent = MouseButtonEvent(
                button: .left,
                isDown: false,
                position: normalizedPosition,
                timestamp: CACurrentMediaTime()
            )
            self.sendMouseButtonEvent(releaseEvent)
        }
    }
    
    /// An async send can suspend. Keep key presses, clicks and their final releases
    /// in order, even when focus is lost between a press and its completion.
    @discardableResult
    private func enqueueHIDTransition(_ send: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = lastHIDTransition
        let next = Task {
            await previous?.value
            await send()
        }
        lastHIDTransition = next
        return next
    }

    private func sendWebRTCInput(type: String, data: [String: JSONValue]) {
        webRTCManager?.sendInputEvent(InputEvent(type: type, data: data))
    }

    private func sendKeyEvent(_ event: KeyEvent, tracked: Bool = true, releasedHIDKey: String? = nil) {
        guard !isTypingPassword || !event.isKeyDown else { return }
        let resolvedKey: String?
        if tracked {
            if event.isKeyDown {
                let hidKey = resolvedHIDKeyOnDown(for: event)
                resolvedKey = trackKeyDown(event.keyCode, hidKey: hidKey)
            } else {
                let release = releaseTrackedKey(event.keyCode)
                guard release.tracked else { return }
                resolvedKey = release.hidKey
            }
        } else {
            resolvedKey = releasedHIDKey ?? KeyboardHID.hidName(forKeyCode: event.keyCode)
        }

        if transportMode == .glkvmWebSocket,
           let key = resolvedKey,
           let ws = glkvmWebSocketClient {
            enqueueHIDTransition {
                try? await ws.sendHidKey(key: key, state: event.isKeyDown)
            }
            return
        }

        #if os(iOS)
        guard transportMode == .webRTC, let resolvedKey,
              let wireKeyCode = KeyboardHID.macKeyCode(forHIDName: resolvedKey) else { return }
        #else
        let wireKeyCode = event.keyCode
        #endif
        sendWebRTCKey(code: wireKeyCode, isDown: event.isKeyDown, modifiers: event.modifiers, timestamp: event.timestamp)
    }

    private func sendWebRTCKey(code: UInt16, isDown: Bool, modifiers: KeyboardModifierFlags, timestamp: CFTimeInterval) {
        sendWebRTCInput(type: "keyboard", data: [
            "keyCode": .int(Int(code)),
            "isKeyDown": .bool(isDown),
            "modifiers": .int(Int(modifiers.rawValue)),
            "timestamp": .double(timestamp),
        ])
    }

    private func sendMouseButtonEvent(_ event: MouseButtonEvent, tracked: Bool = true) {
        guard !isTypingPassword || !event.isDown else { return }
        if tracked, event.isDown, isKeyboardCaptureEnabled {
            #if os(macOS)
            let flags = NSEvent.modifierFlags
            resumePasteModifiers(flags: flags, timestamp: event.timestamp)
            if flags.contains(.command) { flushPendingCommandKeyIfNeeded(timestamp: event.timestamp, modifiers: flags) }
            #elseif os(iOS)
            resumePasteModifiers(flags: hardwareModifierFlags, timestamp: event.timestamp)
            #endif
        }
        if tracked {
            if event.isDown {
                heldMouseButtons[event.button] = event.position
            } else if heldMouseButtons.removeValue(forKey: event.button) == nil {
                return
            }
        }

        if transportMode == .glkvmWebSocket,
           let button = glkvmMouseButtonName(event.button),
           let ws = glkvmWebSocketClient {
            let shouldMove = !isTypingPassword && isGLKVMAbsoluteMouseMode && isNormalized(event.position)
            let absolutePoint = shouldMove ? glkvmAbsolutePoint(fromNormalized: event.position) : nil
            enqueueHIDTransition {
                if let absolutePoint {
                    try? await ws.sendHidMouseMove(toX: absolutePoint.0, toY: absolutePoint.1)
                }
                try? await ws.sendHidMouseButton(button: button, state: event.isDown)
            }
            return
        }

        sendWebRTCInput(type: "mouse-button", data: [
            "button": .int(event.button.rawValue),
            "isDown": .bool(event.isDown),
            "x": .double(event.position.x),
            "y": .double(event.position.y),
            "timestamp": .double(event.timestamp),
        ])
    }
    
    private func sendMouseMoveEvent(_ event: MouseMoveEvent) {
        guard !isTypingPassword else { return }
        if transportMode == .glkvmWebSocket, isGLKVMAbsoluteMouseMode, isNormalized(event.position), let ws = glkvmWebSocketClient {
            let (toX, toY) = glkvmAbsolutePoint(fromNormalized: event.position)
            Task { [weak self] in
                guard self?.isTypingPassword == false else { return }
                try? await ws.sendHidMouseMove(toX: toX, toY: toY)
            }
            return
        }

        if transportMode == .glkvmWebSocket, !isGLKVMAbsoluteMouseMode, let ws = glkvmWebSocketClient {
            let move = PendingRelativeMouseMove(
                deltaX: Int(event.delta.width.rounded()),
                deltaY: Int(event.delta.height.rounded())
            )
            guard move.deltaX != 0 || move.deltaY != 0 else { return }
            Task { [weak self] in
                guard self?.isTypingPassword == false else { return }
                await Self.sendRelativeMouseMove(move, through: ws)
            }
            return
        }

        sendWebRTCInput(type: "mouse-move", data: [
            "x": .double(event.position.x),
            "y": .double(event.position.y),
            "timestamp": .double(event.timestamp),
        ])
    }
    
    private func sendMouseScrollEvent(_ event: MouseScrollEvent, at position: CGPoint? = nil) {
        guard !isTypingPassword else { return }
        if transportMode == .glkvmWebSocket, let ws = glkvmWebSocketClient {
            let dx = Self.clampInt(Int(event.deltaX.rounded()), min: -127, max: 127)
            let dy = Self.clampInt(Int(event.deltaY.rounded()), min: -127, max: 127)
            guard dx != 0 || dy != 0 else { return }
            let point = position.flatMap { isGLKVMAbsoluteMouseMode && isNormalized($0) ? glkvmAbsolutePoint(fromNormalized: $0) : nil }
            enqueueHIDTransition { [weak self] in
                guard let self, !self.isTypingPassword, self.glkvmWebSocketClient === ws else { return }
                if let point {
                    guard (try? await ws.sendHidMouseMove(toX: point.0, toY: point.1)) != nil else { return }
                }
                guard !self.isTypingPassword, self.glkvmWebSocketClient === ws else { return }
                try? await ws.sendHidMouseWheel(deltaX: dx, deltaY: dy)
            }
            return
        }

        if let position, isNormalized(position) {
            sendMouseMoveEvent(MouseMoveEvent(position: position, delta: .zero, timestamp: event.timestamp))
        }
        sendWebRTCInput(type: "mouse-scroll", data: [
            "deltaX": .double(event.deltaX),
            "deltaY": .double(event.deltaY),
            "timestamp": .double(event.timestamp),
        ])
    }

    #if os(macOS)
    func sendKeyCombination(_ keys: [UInt16], modifiers: KeyboardModifierFlags) {
        for keyCode in keys {
            let keyDownEvent = KeyEvent(
                keyCode: keyCode,
                isKeyDown: true,
                modifiers: modifiers,
                timestamp: CACurrentMediaTime()
            )
            sendKeyEvent(keyDownEvent)
        }
        
        // Send key up events after a short delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            for keyCode in keys.reversed() {
                let keyUpEvent = KeyEvent(
                    keyCode: keyCode,
                    isKeyDown: false,
                    modifiers: modifiers,
                    timestamp: CACurrentMediaTime()
                )
                self.sendKeyEvent(keyUpEvent)
            }
        }
    }
    
    #endif

    func sendText(_ text: String) {
        guard !isViewOnly, !isTypingPassword, !text.isEmpty,
              let strokes = KeyboardLayoutMapper.hidStrokes(for: text, layout: effectiveRemoteLayout) else {
            return
        }

        sendTextStrokes(strokes)
    }

    private func sendTextStrokes(_ strokes: [HIDKeyStroke]) {
        if transportMode == .glkvmWebSocket, let ws = glkvmWebSocketClient {
            enqueueHIDTransition { [weak self] in
                var pressedKey: String?
                var shiftHeld = false
                for stroke in strokes {
                    guard let self, !self.isViewOnly, !self.isTypingPassword, self.glkvmWebSocketClient === ws else { return }
                    do {
                        try await Self.sendHIDStroke(stroke, pressedKey: &pressedKey, shiftHeld: &shiftHeld) { key, state in
                            try await ws.sendHidKey(key: key, state: state)
                        }
                    } catch {
                        if let pressedKey { try? await ws.sendHidKey(key: pressedKey, state: false) }
                        if shiftHeld { try? await ws.sendHidKey(key: "ShiftLeft", state: false) }
                        return
                    }
                }
            }
            return
        }

        for stroke in strokes {
            guard let keyCode = KeyboardHID.macKeyCode(forHIDName: stroke.key) else { continue }
            let modifiers: KeyboardModifierFlags = stroke.shift ? .shift : []
            if stroke.shift {
                sendWebRTCInput(type: "keyboard", data: [
                    "keyCode": .int(56),
                    "isKeyDown": .bool(true),
                    "modifiers": .int(Int(modifiers.rawValue)),
                    "timestamp": .double(CACurrentMediaTime()),
                ])
            }
            for isDown in [true, false] {
                sendWebRTCInput(type: "keyboard", data: [
                    "keyCode": .int(Int(keyCode)),
                    "isKeyDown": .bool(isDown),
                    "modifiers": .int(Int(modifiers.rawValue)),
                    "timestamp": .double(CACurrentMediaTime()),
                ])
            }
            if stroke.shift {
                sendWebRTCInput(type: "keyboard", data: [
                    "keyCode": .int(56),
                    "isKeyDown": .bool(false),
                    "modifiers": .int(0),
                    "timestamp": .double(CACurrentMediaTime()),
                ])
            }
        }
    }
    
    isolated deinit {
        for (center, token) in notificationObservers {
            center.removeObserver(token)
        }
        notificationObservers.removeAll()
        webRTCWatchToken = nil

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

    func setStreamRequested(_ requested: Bool) async {
        guard isStreamRequested != requested else { return }
        isStreamRequested = requested
        if transportMode == .glkvmWebSocket, glkvmClient != nil {
            await reconnectGLKVMWebSocket()
        }
    }

    /// Replaces the device WebSocket with a new one, even if the current one still looks open.
    func reconnectGLKVMWebSocket() async {
        disconnectGLKVMWebSocket()
        await reconnectGLKVMWebSocketIfNeeded()
    }

    private func reconnectGLKVMWebSocketIfNeeded() async {
        #if os(iOS)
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
            #if os(iOS)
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
            self.releaseHeldInput()
            self.lastHIDTransition = nil
            self.isGLKVMWebSocketLost = true
        }
    }

    private func isNormalized(_ point: CGPoint) -> Bool {
        point.x >= 0 && point.x <= 1 && point.y >= 0 && point.y <= 1
    }

    private func glkvmAbsolutePoint(fromNormalized point: CGPoint) -> (Int, Int) {
        let clampedX = max(0, min(1, point.x))
        let clampedY = max(0, min(1, point.y))
        let maxAxis = 32767.0

        let signedX = (clampedX * 2.0 - 1.0) * maxAxis
        let signedY = (clampedY * 2.0 - 1.0) * maxAxis

        return (Int(signedX.rounded()), Int(signedY.rounded()))
    }

    nonisolated static func videoContentRect(viewSize: CGSize, videoSize: CGSize?) -> CGRect {
        guard viewSize.width > 0, viewSize.height > 0,
              let videoSize, videoSize.width > 0, videoSize.height > 0 else {
            return CGRect(origin: .zero, size: viewSize)
        }

        let viewAspect = viewSize.width / viewSize.height
        let videoAspect = videoSize.width / videoSize.height

        if viewAspect > videoAspect {
            let contentWidth = viewSize.height * videoAspect
            let xOffset = (viewSize.width - contentWidth) / 2.0
            return CGRect(x: xOffset, y: 0, width: contentWidth, height: viewSize.height)
        } else {
            let contentHeight = viewSize.width / videoAspect
            let yOffset = (viewSize.height - contentHeight) / 2.0
            return CGRect(x: 0, y: yOffset, width: viewSize.width, height: contentHeight)
        }
    }

    nonisolated static func normalizePointInViewToVideo(pointInView: CGPoint, viewSize: CGSize, videoSize: CGSize?) -> CGPoint {
        guard viewSize.width > 0, viewSize.height > 0 else {
            return .zero
        }

        let contentRect = videoContentRect(viewSize: viewSize, videoSize: videoSize)

        let clampedX = max(contentRect.minX, min(contentRect.maxX, pointInView.x))
        let clampedY = max(contentRect.minY, min(contentRect.maxY, pointInView.y))

        let normalizedX = (clampedX - contentRect.minX) / contentRect.width
        let normalizedY = (clampedY - contentRect.minY) / contentRect.height

        return CGPoint(x: max(0, min(1, normalizedX)), y: max(0, min(1, normalizedY)))
    }

    func normalizePointInViewToVideo(pointInView: CGPoint, viewSize: CGSize, videoSize: CGSize?) -> CGPoint {
        Self.normalizePointInViewToVideo(pointInView: pointInView, viewSize: viewSize, videoSize: videoSize)
    }

    private func glkvmMouseButtonName(_ button: MouseButton) -> String? {
        switch button {
        case .left:
            return "left"
        case .right:
            return "right"
        case .middle:
            return "middle"
        }
    }

    private static func sendRelativeMouseMove(_ move: PendingRelativeMouseMove, through ws: GLKVMClient.WebSocketClient) async {
        var remainingX = move.deltaX
        var remainingY = move.deltaY

        while !Task.isCancelled, remainingX != 0 || remainingY != 0 {
            let dx = clampInt(remainingX, min: -127, max: 127)
            let dy = clampInt(remainingY, min: -127, max: 127)
            try? await ws.sendHidMouseRelative(deltaX: dx, deltaY: dy)
            remainingX -= dx
            remainingY -= dy
        }
    }

    private static func clampInt(_ value: Int, min: Int, max: Int) -> Int {
        if value < min { return min }
        if value > max { return max }
        return value
    }
}

// MARK: - Input Event Types
struct KeyEvent {
    let keyCode: UInt16
    let isKeyDown: Bool
    let modifiers: KeyboardModifierFlags
    let timestamp: CFTimeInterval
    #if os(iOS)
    var unmodifiedCharacters: String? = nil
    #endif
}

struct MouseButtonEvent {
    let button: MouseButton
    let isDown: Bool
    let position: CGPoint
    let timestamp: CFTimeInterval
}

struct MouseMoveEvent {
    let position: CGPoint
    let delta: CGSize
    let timestamp: CFTimeInterval
}

struct MouseScrollEvent {
    let deltaX: CGFloat
    let deltaY: CGFloat
    let timestamp: CFTimeInterval
}

enum MouseButton: Int, Codable {
    case left = 0
    case right = 1
    case middle = 2
}

// MARK: - Input Capture Extensions
extension InputManager {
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

#if os(macOS)
// MARK: - Input Validation and Filtering
extension InputManager {
    private func shouldCaptureKeyEvent(_ event: NSEvent) -> Bool {
        // Filter out system key combinations that should remain local
        let systemKeyCombinations: [UInt16] = [
            55, // Command
            56, // Shift
            57, // Option
            58, // Control
            59, // Caps Lock
            60, // Function
        ]
        
        return !systemKeyCombinations.contains(event.keyCode)
    }
    
    private func shouldCaptureMouseEvent(_ event: NSEvent) -> Bool {
        // Filter out mouse events that should remain local
        // This is a basic implementation - you might want to add more sophisticated filtering
        return true
    }
}
#endif
