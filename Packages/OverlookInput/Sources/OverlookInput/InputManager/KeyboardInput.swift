import CoreGraphics
import Foundation
import OverlookDevice
import OverlookFoundation
import QuartzCore
#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS)
import UIKit
#endif

struct KeyEvent {
    let keyCode: UInt16
    let isKeyDown: Bool
    let modifiers: KeyboardModifierFlags
    let timestamp: CFTimeInterval
    var unmodifiedCharacters: String? = nil
}

extension InputManager {
    func resolvedHIDKeyOnDown(for event: KeyEvent) -> String? {
        guard let physicalKey = KeyboardHID.hidName(forKeyCode: event.keyCode) else { return nil }
        let isShortcutChord = !event.modifiers.intersection([.command, .control, .option]).isEmpty
        if remoteLayoutOverride == nil || isShortcutChord {
            return physicalKey
        }
        let localLayout: KeyboardLayoutKind
        #if os(iOS) || os(visionOS)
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
    func trackKeyDown(_ keyCode: UInt16, hidKey: String?) -> String? {
        if let existing = heldRemoteHIDKeys[keyCode] {
            if !heldKeyCodes.contains(keyCode) {
                heldKeyCodes.append(keyCode)
            }
            updateHeldInputWatchdog()
            return existing
        }
        if !heldKeyCodes.contains(keyCode) {
            heldKeyCodes.append(keyCode)
        }
        if let hidKey {
            heldRemoteHIDKeys[keyCode] = hidKey
        }
        updateHeldInputWatchdog()
        return hidKey
    }

    /// Removes a previously tracked key and returns the exact HID key name that was pressed,
    /// or `nil` if the key press was never forwarded.
    func releaseTrackedKey(_ keyCode: UInt16) -> (tracked: Bool, hidKey: String?) {
        guard let index = heldKeyCodes.firstIndex(of: keyCode) else { return (false, nil) }
        heldKeyCodes.remove(at: index)
        let hidKey = heldRemoteHIDKeys.removeValue(forKey: keyCode) ?? KeyboardHID.hidName(forKeyCode: keyCode)
        updateHeldInputWatchdog()
        return (true, hidKey)
    }

    #if os(macOS)
    /// The first click belongs to Overlook. Nothing reaches the guest until capture succeeds.
    public func grabVideoInput(in window: NSWindow) {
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

    public func releaseExclusiveControl(preservingPaste: Bool = false) {
        if hasExclusiveControl { releaseHeldInput(preservingPaste: preservingPaste) }
    }

    /// Handle the viewer's clipboard and release shortcuts before forwarding guest input.
    func handleExclusiveKey(_ event: NSEvent) {
        guard hasExclusiveControl else { return }
        guard canControlVideo else {
            releaseExclusiveControl()
            return
        }
        let code = event.keyCode
        if handleClipboardShortcut(event, in: NSApp?.keyWindow) { return }
        if event.type == .keyDown, event.isARepeat { return }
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

    func resumePasteModifiers(flags: KeyboardModifierFlags, timestamp: TimeInterval) {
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

    public func startKeyboardCapture() {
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

    public func stopKeyboardCapture() {
        isKeyboardCaptureEnabled = false
        releaseHeldInput()
        #if os(macOS)
        if let monitor = keyEventMonitor {
            NSEvent.removeMonitor(monitor)
            keyEventMonitor = nil
        }
        #endif
    }

    #if os(macOS)
    func handleKeyEvent(_ event: NSEvent) {
        guard isKeyboardCaptureEnabled else { return }
        if handleClipboardShortcut(event, in: event.window ?? NSApp?.keyWindow) { return }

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

            if isKeyDown, event.isARepeat {
                return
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
                   let keyName = KeyboardHID.hidName(forKeyCode: keyCode),
                   !heldKeyCodes.contains(pending),
                   !heldKeyCodes.contains(keyCode),
                   !heldRemoteHIDKeys.values.contains(metaKey),
                   !heldRemoteHIDKeys.values.contains(keyName) {
                    activeCommandKeyCode = pending
                    pendingCommandKeyCode = nil
                    commandKeySentToRemote = true
                    trackKeyDown(pending, hidKey: metaKey)
                    trackKeyDown(keyCode, hidKey: keyName)

                    dispatchHID(for: ws, expectedEpoch: connectionEpoch) {
                        _ = ws.enqueueHidKey(key: metaKey, state: true)
                        _ = ws.enqueueHidKey(key: keyName, state: true)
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

    #elseif os(iOS) || os(visionOS)
    public func handleHardwareKey(
        _ key: UIKey,
        isDown: Bool,
        modifiers: UIKeyModifierFlags? = nil,
        extraModifiers: UIKeyModifierFlags = []
    ) {
        guard let code = KeyboardHID.keyCode(for: key.keyCode) else { return }
        handleHardwareKeyCode(
            code,
            isDown: isDown,
            flags: modifiers ?? key.modifierFlags,
            extraModifiers: extraModifiers,
            unmodifiedCharacters: key.charactersIgnoringModifiers
        )
    }
    #endif

    private static let syntheticModifierOrder: [(flag: KeyboardModifierFlags, keyCode: UInt16)] = [
        (.control, 59),
        (.option, 58),
        (.command, 55),
        (.shift, 56),
    ]

    private static func syntheticModifierKeyCodes(for flags: KeyboardModifierFlags) -> [UInt16] {
        syntheticModifierOrder.compactMap { entry in
            flags.contains(entry.flag) ? entry.keyCode : nil
        }
    }

    private func isModifierAlreadyHeld(_ modifierCode: UInt16) -> Bool {
        if heldKeyCodes.contains(modifierCode) || physicalHeldKeyCodes.contains(modifierCode) {
            return true
        }
        guard let targetModifier = KeyboardHID.modifier(forKeyCode: modifierCode) else {
            return false
        }
        return heldKeyCodes.contains(where: { KeyboardHID.modifier(forKeyCode: $0) == targetModifier }) ||
            physicalHeldKeyCodes.contains(where: { KeyboardHID.modifier(forKeyCode: $0) == targetModifier })
    }

    func handleHardwareKeyCode(
        _ code: UInt16,
        isDown: Bool,
        flags: KeyboardModifierFlags,
        extraModifiers: KeyboardModifierFlags = [],
        unmodifiedCharacters: String? = nil
    ) {
        if isTypingPassword, KeyboardHID.hidName(forKeyCode: code) != "Escape" {
            if !isDown {
                physicalHeldKeyCodes.remove(code)
                #if os(iOS) || os(visionOS)
                hardwareKeys.remove(code)
                #endif
                sendKeyEvent(KeyEvent(keyCode: code, isKeyDown: false, modifiers: flags,
                                      timestamp: CACurrentMediaTime()))
                releaseSyntheticModifiers(for: code, flags: flags, timestamp: CACurrentMediaTime())
            }
            return
        }

        #if os(iOS) || os(visionOS)
        hardwareModifierFlags = flags
        #endif

        if isDown {
            guard isKeyboardCaptureEnabled, canControlVideo else { return }
            let inserted = physicalHeldKeyCodes.insert(code).inserted
            #if os(iOS) || os(visionOS)
            hardwareKeys.insert(code)
            #endif
            guard inserted else { return }
        } else {
            let wasPhysical = physicalHeldKeyCodes.remove(code) != nil
            #if os(iOS) || os(visionOS)
            let wasHardware = hardwareKeys.remove(code) != nil
            #else
            let wasHardware = false
            #endif
            guard wasPhysical || wasHardware || heldKeyCodes.contains(code) ||
                    syntheticModifiersByKeyCode[code] != nil || suppressedKeyUps.contains(code) else {
                return
            }
        }

        let timestamp = CACurrentMediaTime()

        if RemoteKeyboardShortcut.isModifierKey(code) {
            // UIKit supplies sided down/up events. Do not infer a side from the aggregate flags.
            if !isDown, clipboardCapture.action(event: .flagsChanged, keyCode: code, flags: flags,
                                                isRepeat: false, held: heldKeyCodes,
                                                shortcuts: remoteKeyboardShortcuts) == .consume {
                return
            }
            sendKeyEvent(KeyEvent(keyCode: code, isKeyDown: isDown, modifiers: flags,
                                  timestamp: timestamp, unmodifiedCharacters: unmodifiedCharacters))
            return
        }

        if !isDown, suppressedKeyUps.remove(code) != nil {
            releaseSyntheticModifiers(for: code, flags: flags, timestamp: timestamp)
            if !heldKeyCodes.contains(code) {
                return
            }
        }

        let combinedFlags = flags.union(extraModifiers)

        if isDown {
            if extraModifiers.isEmpty {
                switch clipboardCapture.action(event: .keyDown, keyCode: code, flags: flags,
                                               isRepeat: false, held: heldKeyCodes, shortcuts: remoteKeyboardShortcuts,
                                               isPasting: isPasteInProgress) {
                case .cancelPaste:
                    cancelPaste()
                    return
                case .paste(let releases):
                    for releaseCode in releases {
                        sendKeyEvent(KeyEvent(keyCode: releaseCode, isKeyDown: false, modifiers: [], timestamp: timestamp))
                    }
                    #if os(iOS) || os(visionOS)
                    if let client = glkvmClient { typeClipboard(to: client, requiresCapture: true) }
                    #endif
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

                if let action = remoteKeyboardShortcuts.action(forKeyCode: code, modifiers: flags),
                   !action.isClipboardAction, isRemoteKeyboardActionAvailable(action) {
                    suppressedKeyUps.insert(code)
                    performRemoteKeyboardAction(action)
                    return
                }
            }

            resumePasteModifiers(flags: flags, timestamp: timestamp)

            if !extraModifiers.isEmpty {
                var pressedSynthetic: [UInt16] = []
                for modCode in Self.syntheticModifierKeyCodes(for: extraModifiers) where modCode != code {
                    guard !isModifierAlreadyHeld(modCode) else { continue }
                    pressedSynthetic.append(modCode)
                    sendKeyEvent(KeyEvent(keyCode: modCode, isKeyDown: true, modifiers: combinedFlags, timestamp: timestamp))
                }
                if !pressedSynthetic.isEmpty {
                    syntheticModifiersByKeyCode[code] = pressedSynthetic
                }
            }

            sendKeyEvent(KeyEvent(keyCode: code, isKeyDown: true, modifiers: combinedFlags,
                                  timestamp: timestamp, unmodifiedCharacters: unmodifiedCharacters))
        } else {
            if isKeyboardCaptureEnabled,
               clipboardCapture.action(event: .keyUp, keyCode: code, flags: flags,
                                       isRepeat: false, held: heldKeyCodes, shortcuts: remoteKeyboardShortcuts,
                                       isPasting: isPasteInProgress) == .consume,
               !heldKeyCodes.contains(code) {
                releaseSyntheticModifiers(for: code, flags: flags, timestamp: timestamp)
                return
            }

            sendKeyEvent(KeyEvent(keyCode: code, isKeyDown: false, modifiers: flags,
                                  timestamp: timestamp, unmodifiedCharacters: unmodifiedCharacters))
            releaseSyntheticModifiers(for: code, flags: flags, timestamp: timestamp)
        }
    }

    private func releaseSyntheticModifiers(for keyCode: UInt16, flags: KeyboardModifierFlags, timestamp: CFTimeInterval) {
        guard let syntheticModifiers = syntheticModifiersByKeyCode.removeValue(forKey: keyCode) else { return }
        for modCode in syntheticModifiers.reversed() {
            let stillPhysicallyHeld = physicalHeldKeyCodes.contains(modCode)
            let stillNeededByAnotherKey = syntheticModifiersByKeyCode.values.contains { $0.contains(modCode) }
            guard !stillPhysicallyHeld, !stillNeededByAnotherKey else { continue }
            sendKeyEvent(KeyEvent(keyCode: modCode, isKeyDown: false, modifiers: flags, timestamp: timestamp))
        }
    }

    public func shortcuts(for connection: String?) -> RemoteKeyboardShortcuts {
        if shortcutConnection == connection?.lowercased() { return remoteKeyboardShortcuts }
        return RemoteKeyboardShortcuts.load(for: connection)
    }

    @discardableResult
    public func setRemoteKeyboardShortcut(_ shortcut: RemoteKeyboardShortcut?, for action: RemoteKeyboardAction,
                                          connection: String?) -> String? {
        if let error = RemoteKeyboardShortcuts.save(shortcut, for: action, connection: connection) { return error }
        remoteKeyboardShortcuts = RemoteKeyboardShortcuts.load(for: shortcutConnection)
        return nil
    }

    /// Key actions are sent over the GLKVM HID WebSocket only; with the WebRTC transport their
    /// shortcuts are not matched and the keys are forwarded as usual. Paste works with both.
    public func isRemoteKeyboardActionAvailable(_ action: RemoteKeyboardAction) -> Bool {
        action.remoteKeys.isEmpty || transportMode == .glkvmWebSocket
    }

    public func canSendKeyChord(_ keys: [String]) -> Bool {
        guard !keys.isEmpty,
              keys.allSatisfy({ !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }),
              !isViewOnly, !isTypingPassword, canControlVideo else {
            return false
        }
        switch transportMode {
        case .glkvmWebSocket:
            return true
        case .webRTC:
            return keys.allSatisfy { KeyboardHID.macKeyCode(forHIDName: $0) != nil }
        }
    }

    public func sendRemoteKeyChord(_ keys: [String]) {
        guard canSendKeyChord(keys) else { return }
        #if os(macOS)
        var heldModifiers: [UInt16] = []
        if commandKeySentToRemote, let code = activeCommandKeyCode {
            heldModifiers.append(code)
        }
        for code in heldKeyCodes.reversed() where KeyboardHID.modifier(forKeyCode: code) != nil {
            if !heldModifiers.contains(code) {
                heldModifiers.append(code)
            }
        }
        clearPendingCommandKey()

        switch transportMode {
        case .glkvmWebSocket:
            guard let ws = glkvmWebSocketClient else { return }
            let releases = heldModifiers.compactMap { releaseTrackedKey($0).hidKey }
            sendHIDChord(keys, releasing: releases, through: ws)
        case .webRTC:
            let timestamp = CACurrentMediaTime()
            for keyCode in heldModifiers {
                sendKeyEvent(KeyEvent(keyCode: keyCode, isKeyDown: false, modifiers: [], timestamp: timestamp))
            }
            sendWebRTCChord(keys)
        }
        #elseif os(iOS) || os(visionOS)
        let modifiers = clipboardCapture.suspendModifiers(held: heldKeyCodes)
        switch transportMode {
        case .glkvmWebSocket:
            guard let ws = glkvmWebSocketClient else { return }
            let releases = modifiers.compactMap { releaseTrackedKey($0).hidKey }
            sendHIDChord(keys, releasing: releases, through: ws)
        case .webRTC:
            let timestamp = CACurrentMediaTime()
            for keyCode in modifiers {
                sendKeyEvent(KeyEvent(keyCode: keyCode, isKeyDown: false, modifiers: [], timestamp: timestamp))
            }
            sendWebRTCChord(keys)
        }
        #endif
    }

    #if os(macOS)
    private static let shiftControlOptionKeyCodes: Set<UInt16> = [56, 60, 59, 62, 58, 61]
    #endif

    public func performRemoteKeyboardAction(_ action: RemoteKeyboardAction) {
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
        #elseif os(iOS) || os(visionOS)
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
        let epoch = connectionEpoch
        let dwellNs = tapPulseDurationNs
        #if os(iOS) || os(visionOS)
        let canSend = { [weak self] in
            self?.canControlVideo == true && self?.isTypingPassword == false &&
                self?.glkvmWebSocketClient === ws && self?.connectionEpoch == epoch
        }
        #else
        let canSend = { [weak self] in
            self?.glkvmWebSocketClient === ws && self?.connectionEpoch == epoch
        }
        #endif
        enqueueHIDTransition {
            for key in releases {
                _ = ws.enqueueHidKey(key: key, state: false)
            }
            guard canSend() else { return }
            // Press the keys as one combination and release all of them, even if a press failed.
            var pressed: [String] = []
            for key in keys {
                guard canSend() else { break }
                guard ws.enqueueHidKey(key: key, state: true) else { break }
                pressed.append(key)
            }
            if !pressed.isEmpty, dwellNs > 0, canSend() {
                try? await Task.sleep(for: .nanoseconds(dwellNs), tolerance: .zero, clock: .continuous)
            }
            for key in pressed.reversed() {
                _ = ws.enqueueHidKey(key: key, state: false)
            }
        }
    }

    #if os(macOS)
    func clearPendingCommandKey() {
        pendingCommandKeyCode = nil
        activeCommandKeyCode = nil
        commandKeySentToRemote = false
    }

    func flushPendingCommandKeyIfNeeded(timestamp: TimeInterval, modifiers: KeyboardModifierFlags) {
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

    static func sendHIDStroke(
        _ stroke: HIDKeyStroke,
        pressed: inout [String],
        dwellNs: UInt64 = 0,
        checkPress: @MainActor () throws -> Void = {},
        via sendKey: @MainActor (String, Bool) async throws -> Void
    ) async throws {
        for key in stroke.keys {
            try checkPress()
            pressed.append(key)
            try await sendKey(key, true)
        }
        if dwellNs > 0, !pressed.isEmpty {
            try checkPress()
            try await Task.sleep(for: .nanoseconds(dwellNs), tolerance: .zero, clock: .continuous)
            try checkPress()
        }
        while let key = pressed.last {
            try await sendKey(key, false)
            pressed.removeLast()
        }
    }

    func sendKeyEvent(_ event: KeyEvent, tracked: Bool = true, releasedHIDKey: String? = nil) {
        guard !isTypingPassword || !event.isKeyDown else { return }
        let resolvedKey: String?
        if tracked {
            if event.isKeyDown {
                if heldKeyCodes.contains(event.keyCode) {
                    return
                }
                let hidKey = resolvedHIDKeyOnDown(for: event)
                if let hidKey, heldRemoteHIDKeys.values.contains(hidKey) {
                    return
                }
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
            dispatchHID(for: ws, expectedEpoch: connectionEpoch) {
                _ = ws.enqueueHidKey(key: key, state: event.isKeyDown)
            }
            return
        }

        #if os(iOS) || os(visionOS)
        guard transportMode == .webRTC, let resolvedKey,
              let wireKeyCode = KeyboardHID.macKeyCode(forHIDName: resolvedKey) else { return }
        #else
        let wireKeyCode = event.keyCode
        #endif
        sendWebRTCKey(code: wireKeyCode, isDown: event.isKeyDown, modifiers: event.modifiers, timestamp: event.timestamp)
    }

    func sendWebRTCKey(code: UInt16, isDown: Bool, modifiers: KeyboardModifierFlags, timestamp: CFTimeInterval) {
        sendWebRTCInput(type: "keyboard", data: [
            "keyCode": .int(Int(code)),
            "isKeyDown": .bool(isDown),
            "modifiers": .int(Int(modifiers.rawValue)),
            "timestamp": .double(timestamp),
        ])
    }

    #if os(macOS)
    public func sendKeyCombination(_ keys: [UInt16], modifiers: KeyboardModifierFlags) {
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

    public func sendText(_ text: String) {
        guard !isViewOnly, !isTypingPassword, !text.isEmpty,
              let strokes = KeyboardLayoutMapper.hidStrokes(for: text, layout: effectiveRemoteLayout) else {
            return
        }

        sendTextStrokes(strokes)
    }

    private func sendTextStrokes(_ strokes: [HIDKeyStroke]) {
        if transportMode == .glkvmWebSocket, let ws = glkvmWebSocketClient {
            guard !strokes.isEmpty else { return }
            let epoch = connectionEpoch
            let dwellNs = tapPulseDurationNs

            func enqueueStroke(_ stroke: HIDKeyStroke, on ws: GLKVMClient.WebSocketClient) -> [String] {
                var pressed: [String] = []
                for key in stroke.keys {
                    guard ws.enqueueHidKey(key: key, state: true) else { break }
                    pressed.append(key)
                }
                return pressed
            }

            func releasePressed(_ pressed: [String], on ws: GLKVMClient.WebSocketClient) {
                for key in pressed.reversed() {
                    _ = ws.enqueueHidKey(key: key, state: false)
                }
            }

            if lastHIDTransition == nil {
                let firstPressed = enqueueStroke(strokes[0], on: ws)
                if dwellNs == 0, strokes.count == 1 {
                    releasePressed(firstPressed, on: ws)
                    return
                }
                let remainingStrokes = Array(strokes.dropFirst())
                enqueueHIDTransition { [weak self] in
                    if !firstPressed.isEmpty, dwellNs > 0,
                       let self, !self.isViewOnly, !self.isTypingPassword,
                       self.glkvmWebSocketClient === ws, self.connectionEpoch == epoch {
                        try? await Task.sleep(for: .nanoseconds(dwellNs), tolerance: .zero, clock: .continuous)
                    }
                    releasePressed(firstPressed, on: ws)
                    for stroke in remainingStrokes {
                        guard let self, !self.isViewOnly, !self.isTypingPassword,
                              self.glkvmWebSocketClient === ws, self.connectionEpoch == epoch else { return }
                        let pressed = enqueueStroke(stroke, on: ws)
                        if !pressed.isEmpty, dwellNs > 0,
                           !self.isViewOnly, !self.isTypingPassword,
                           self.glkvmWebSocketClient === ws, self.connectionEpoch == epoch {
                            try? await Task.sleep(for: .nanoseconds(dwellNs), tolerance: .zero, clock: .continuous)
                        }
                        releasePressed(pressed, on: ws)
                    }
                }
                return
            }

            enqueueHIDTransition { [weak self] in
                for stroke in strokes {
                    guard let self, !self.isViewOnly, !self.isTypingPassword,
                          self.glkvmWebSocketClient === ws, self.connectionEpoch == epoch else { return }
                    let pressed = enqueueStroke(stroke, on: ws)
                    if !pressed.isEmpty, dwellNs > 0,
                       !self.isViewOnly, !self.isTypingPassword,
                       self.glkvmWebSocketClient === ws, self.connectionEpoch == epoch {
                        try? await Task.sleep(for: .nanoseconds(dwellNs), tolerance: .zero, clock: .continuous)
                    }
                    releasePressed(pressed, on: ws)
                }
            }
            return
        }

        for stroke in strokes {
            sendWebRTCChord(stroke.keys)
        }
    }

    func sendWebRTCChord(_ keys: [String]) {
        let codes = keys.compactMap(KeyboardHID.macKeyCode(forHIDName:))
        guard codes.count == keys.count else { return }
        var flags: KeyboardModifierFlags = []
        for code in codes {
            if let modifier = KeyboardHID.modifier(forKeyCode: code) { flags.insert(modifier) }
            sendWebRTCKey(code: code, isDown: true, modifiers: flags, timestamp: CACurrentMediaTime())
        }
        for code in codes.reversed() {
            if let modifier = KeyboardHID.modifier(forKeyCode: code) { flags.remove(modifier) }
            sendWebRTCKey(code: code, isDown: false, modifiers: flags, timestamp: CACurrentMediaTime())
        }
    }

    #if os(macOS)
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
    #endif
}
