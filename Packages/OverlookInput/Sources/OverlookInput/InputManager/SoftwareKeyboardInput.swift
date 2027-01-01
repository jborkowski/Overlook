#if os(iOS) || os(visionOS)
import Foundation
import OverlookDevice
import OverlookFoundation
import UIKit

extension InputManager {
    public func handleSoftwareText(_ text: String, modifiers: UIKeyModifierFlags = []) {
        let plainText = Self.plainTextForRemotePaste(text)
        guard !plainText.isEmpty else { return }
        enqueueSoftwareInput(.text(plainText, modifiers))
    }

    public func sendSpecialKey(_ key: UIKeyboardHIDUsage, modifiers: UIKeyModifierFlags = []) {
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
                            await self.typePastedText(text, client: client, keymap: self.remoteTypingKeymap, releases: nil,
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
        func chord(for stroke: HIDKeyStroke) -> [String] {
            let keys = stroke.keys
            return modifierKeys.compactMap { flag, key in
                modifiers.contains(flag) && !keys.contains(key) ? key : nil
            } + keys
        }
        if transportMode == .glkvmWebSocket, let ws = glkvmWebSocketClient {
            let transition = enqueueHIDTransition { [weak self] in
                for stroke in strokes {
                    var pressed: [String] = []
                    for key in chord(for: stroke) {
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
            for stroke in strokes {
                guard stillActive() else { return }
                sendWebRTCChord(chord(for: stroke))
            }
        }
    }
}
#endif
