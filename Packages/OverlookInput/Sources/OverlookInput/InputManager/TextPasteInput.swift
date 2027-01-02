import Foundation
import OverlookDevice
import OverlookFoundation
#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS)
import UIKit
#endif

extension InputManager {
    public var canTypeMacClipboard: Bool {
        canControlVideo && glkvmClient != nil && !isPasteInProgress && pasteErrorMessage == nil
    }

    #if os(macOS)
    public func typeMacClipboard(in window: NSWindow, to client: GLKVMClient) {
        guard glkvmClient === client, canTypeMacClipboard, ExclusiveKeyboard.hasFocus(in: window) else { return }
        releaseHeldInput()
        pasteClipboardToRemote(in: window, requiresCapture: false)
    }

    func pasteClipboardToRemote(in window: NSWindow, requiresCapture: Bool) {
        guard canTypeMacClipboard, let client = glkvmClient else { return }
        let releases = lastHIDTransition
        let configuredKeymap = remoteTypingKeymap
        startPaste(client: client, keymap: configuredKeymap, releases: releases, readText: {
            NSPasteboard.general.string(forType: .string)
        }, stillActive: { [weak self] in
            guard let self else { return false }
            return self.glkvmClient === client && self.canControlVideo &&
                ExclusiveKeyboard.hasFocus(in: window) && (!requiresCapture || self.isKeyboardCaptureEnabled)
        })
    }

    #elseif os(iOS) || os(visionOS)
    public func typeClipboard(to client: GLKVMClient, requiresCapture: Bool = false,
                              readText: () -> String? = { UIPasteboard.general.string }) {
        // UIKit associates paste intent with the menu or key event, not the later typing task.
        guard glkvmClient === client, canTypeMacClipboard, !requiresCapture || isKeyboardCaptureEnabled,
              let text = readText() else { return }
        if !requiresCapture { releaseHeldInput() }
        startPaste(client: client, keymap: remoteTypingKeymap, releases: lastHIDTransition, readText: { text },
                   stillActive: { [weak self] in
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
    func launchTypingTask(source: TypingSource,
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
        } else if let resolved = remoteTypingKeymap {
            keymap = resolved
        } else {
            keymap = try? await client.getSystemConfig().keymap
        }
        try Task.checkCancellation()
        await releases?.value
        try Task.checkCancellation()
        guard !isViewOnly, stillActive() else { return nil }
        return .some(keymap)
    }

    /// Keep the HTTP request in this task so cancellation also interrupts the active chunk.
    public func startPaste(client: GLKVMClient, keymap configuredKeymap: String?, releases: Task<Void, Never>?,
                           readText: @escaping () -> String?, stillActive: @escaping () -> Bool, fromClipboard: Bool = true) {
        launchTypingTask(source: .clipboard) { [weak self] _ in
            // Leave the event tap before reading plain text for this explicit action.
            guard let self, !Task.isCancelled, stillActive(), let text = readText() else { return }
            await self.typePastedText(text, client: client, keymap: configuredKeymap, releases: releases,
                                      stillActive: stillActive, fromClipboard: fromClipboard)
        }
    }

    func typePastedText(_ text: String, client: GLKVMClient, keymap: String?, releases: Task<Void, Never>?,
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
                try await sendPasteChunk(chunk, keymap: effectiveKeymap, client: client)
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

    private func sendPasteChunk(_ chunk: String, keymap: String?, client: GLKVMClient) async throws {
        func sendText(_ text: Substring) async throws {
            guard !text.isEmpty else { return }
            try Task.checkCancellation()
            let payload = KeyboardLayoutMapper.hidPrintPayload(for: String(text), remoteKeymap: keymap)
            try await client.hidPrint(text: payload.text, keymap: payload.keymap, limit: 0)
        }

        var start = chunk.startIndex
        if KeyboardLayoutKind(identifier: keymap) == .colemakPL {
            // The KVM's en-us print map can't express Option chords.
            for index in chunk.indices {
                guard let stroke = KeyboardLayoutMapper.hidStroke(for: chunk[index], layout: .colemakPL),
                      stroke.option else { continue }
                try await sendText(chunk[start..<index])
                try Task.checkCancellation()
                try await client.sendHidShortcut(keys: stroke.keys)
                start = chunk.index(after: index)
            }
        }
        try await sendText(chunk[start...])
    }

    public func typeRemoteLoginPassword(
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
        let configuredKeymap = Self.nonEmptyKeymap(device.pasteKeymap) ?? remoteTypingKeymap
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
    public func startTypingPassword(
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

                let dwellNs = self.tapPulseDurationNs
                var pressed: [String] = []
                do {
                    for stroke in strokes {
                        try Task.checkCancellation()
                        guard !self.isViewOnly, stillActive() else { return }
                        try await Self.sendHIDStroke(stroke, pressed: &pressed, dwellNs: dwellNs, checkPress: {
                            try Task.checkCancellation()
                            guard !self.isViewOnly, stillActive() else { throw CancellationError() }
                        }, via: sendKey)
                    }
                } catch {
                    if !pressed.isEmpty, canRelease() {
                        let cleanup = Task { @MainActor [pressed] in
                            for key in pressed.reversed() { try? await sendKey(key, false) }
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
        if let task {
            let barrierID = UUID()
            lastHIDTransitionID = barrierID
            lastHIDTransition = Task { @MainActor [weak self] in
                await task.value
                if let self, self.lastHIDTransitionID == barrierID {
                    self.lastHIDTransition = nil
                    self.lastHIDTransitionID = nil
                }
            }
        }
        return task
    }

    /// Stops the running paste. Cancelling the request in flight makes the device stop typing;
    /// text already typed stays. Nothing is retried and no error is shown.
    public func cancelPaste() {
        pasteTask?.cancel()
        clearTypingState()
    }

    private func clearTypingState() {
        activeTypingTaskID = nil
        pasteTask = nil
        typingSource = nil
        pasteProgress = nil
        #if os(iOS) || os(visionOS)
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
    static func plainTextForRemotePaste(_ text: String) -> String {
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
}
