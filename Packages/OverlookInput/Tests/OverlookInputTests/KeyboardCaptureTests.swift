import Foundation
import OverlookFoundation
import OverlookInput
import Testing

#if os(macOS)
import AppKit
import Carbon

/// Uses synthetic key codes only. No event tap, permissions or connected KVM required.
struct KeyboardCaptureTests {
    @MainActor
    @Test func clipboardShortcutCaptureAndScopedPreferences() throws {
        let suite = "Overlook.ClipboardTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = "Demo-PC:443", second = "demo-pc:8443"
        var bindings = RemoteKeyboardShortcuts.load(for: first, from: defaults)
        var capture = ClipboardShortcutCapture()
        let c = UInt16(kVK_ANSI_C), v = UInt16(kVK_ANSI_V), o = UInt16(kVK_ANSI_O)
        let chord: NSEvent.ModifierFlags = [.shift, .command]
        func route(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags,
                   key: UInt16 = UInt16(kVK_ANSI_V), repeated: Bool = false,
                   held: [UInt16] = []) -> ClipboardShortcutCapture.Action {
            capture.action(type: type, keyCode: key, flags: flags, isRepeat: repeated, held: held, shortcuts: bindings)
        }
        let escape = UInt16(kVK_Escape)
        func escapeAction(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags = [],
                          pasting: Bool, repeated: Bool = false) -> ClipboardShortcutCapture.Action {
            capture.action(type: type, keyCode: escape, flags: flags, isRepeat: repeated,
                           held: [], shortcuts: bindings, isPasting: pasting)
        }
        #expect(escapeAction(.keyDown, pasting: false) == .forward)
        #expect(escapeAction(.keyDown, [.control, .shift], pasting: true) == .forward)
        #expect(escapeAction(.keyDown, pasting: true) == .cancelPaste)
        #expect(escapeAction(.keyDown, pasting: false, repeated: true) == .consume)
        #expect(escapeAction(.keyUp, pasting: false) == .consume)
        #expect(escapeAction(.keyDown, pasting: false) == .forward)
        for key in [c, v] {
            for flags: NSEvent.ModifierFlags in [.command, .control, [.control, .shift], [.control, .command]] {
                #expect(bindings.action(forKeyCode: key, modifiers: flags) == nil)
                #expect(route(.keyDown, flags, key: key) == .forward)
                #expect(route(.keyDown, flags, key: key, repeated: true, held: [key]) == .forward)
                #expect(route(.keyUp, [], key: key) == .forward)
            }
        }
        for flags: NSEvent.ModifierFlags in [[.command, .shift, .function], [.command, .control, .shift],
                                              [.command, .option, .shift], [], .shift] {
            #expect(route(.keyDown, flags) == .forward)
        }
        #expect(route(.keyDown, chord, key: c) == .forward)
        #expect(route(.keyDown, chord, key: o) == .forward)
        #expect(route(.keyDown, chord, held: [v]) == .forward)
        for command in [UInt16(kVK_Command), UInt16(kVK_RightCommand)] {
            for shift in [UInt16(kVK_Shift), UInt16(kVK_RightShift)] {
                #expect(route(.keyDown, chord.union(.capsLock), held: [command, shift]) == .paste(release: [shift, command]))
                #expect(route(.keyDown, chord, repeated: true) == .consume)
                #expect(route(.flagsChanged, .shift, key: command) == .consume)
                #expect(route(.flagsChanged, [], key: shift) == .consume)
                #expect(route(.keyUp, []) == .consume)
                #expect(capture.resumeModifiers(flags: []) == [])
                #expect(route(.keyDown, chord, held: [shift, command]) == .paste(release: [command, shift]))
                #expect(route(.keyUp, chord) == .consume)
                #expect(route(.keyDown, chord) == .paste(release: []))
                #expect(route(.keyUp, chord) == .consume)
                #expect(route(.flagsChanged, .command, key: shift) == .consume)
                #expect(route(.keyDown, .command) == .forward)
                #expect(capture.resumeModifiers(flags: .command) == [command])
            }
        }
        func save(_ shortcut: RemoteKeyboardShortcut?, _ action: RemoteKeyboardAction, _ connection: String?) -> String? {
            RemoteKeyboardShortcuts.save(shortcut, for: action, connection: connection, in: defaults)
        }
        let custom = RemoteKeyboardShortcut(keyCode: o, modifiers: [.control, .option])
        let drop = RemoteKeyboardShortcut(keyCode: v, modifiers: .command)
        let otherOCR = RemoteKeyboardShortcut(keyCode: o, modifiers: [.command, .option])
        #expect(save(custom, .paste, nil) != nil)
        #expect(save(drop, .paste, first) != nil)
        #expect(save(KeyboardRelease.controlShiftEscape.shortcut, .paste, first) != nil)
        #expect(save(custom, .paste, first) == nil)
        #expect(save(custom, .copyScreenText, first) != nil)
        #expect(save(custom, .insert, second) != nil)
        #expect(save(otherOCR, .copyScreenText, first) == nil)
        bindings = .load(for: "DEMO-PC:443", from: defaults)
        #expect(bindings[.paste] == custom && bindings[.copyScreenText] == otherOCR)
        #expect(route(.keyDown, chord) == .forward)
        for control in [UInt16(kVK_Control), UInt16(kVK_RightControl)] {
            for option in [UInt16(kVK_Option), UInt16(kVK_RightOption)] {
                #expect(route(.keyDown, [.control, .option], key: o, held: [control, option]) == .paste(release: [option, control]))
                #expect(route(.keyUp, [], key: o) == .consume)
                #expect(capture.resumeModifiers(flags: [.option, .control]) == [control, option])
            }
        }
        let leftCommand = UInt16(kVK_Command), rightCommand = UInt16(kVK_RightCommand)
        let rightShift = UInt16(kVK_RightShift)
        #expect(capture.suspendModifiers(held: [leftCommand, o, rightCommand, rightShift])
                == [rightShift, rightCommand, leftCommand])
        #expect(route(.flagsChanged, [.shift, .command], key: rightCommand) == .consume)
        #expect(capture.resumeModifiers(flags: [.shift, .command]) == [leftCommand, rightShift])
        #expect(route(.keyDown, [.command, .option], key: o) == .selectText)
        #expect(route(.keyDown, [.command, .option], key: o, repeated: true) == .consume)
        #expect(route(.keyUp, [], key: o) == .consume)
        #expect(save(nil, .paste, first) == nil && save(nil, .copyScreenText, first) == nil)
        bindings = .load(for: first, from: defaults)
        #expect(bindings[.paste] == nil && bindings[.copyScreenText] == nil)
        #expect(route(.keyDown, chord) == .forward)
        let defaultPaste = RemoteKeyboardAction.paste.defaultShortcut!
        #expect(save(defaultPaste, .insert, first) != nil)
        let insert = RemoteKeyboardShortcut(keyCode: UInt16(kVK_ANSI_I), modifiers: [.control, .option])
        #expect(save(insert, .insert, first) == nil)
        #expect(RemoteKeyboardShortcuts.load(for: second, from: defaults)[.insert] == insert)
        #expect(RemoteKeyboardShortcuts.load(for: second, from: defaults)[.paste] == defaultPaste)

        // Old preferences include an explicit null as well as an absent entry.
        for legacy: RemoteKeyboardShortcut? in [drop, custom, nil] {
            let old: [String: RemoteKeyboardShortcut?] = ["paste": legacy]
            defaults.set(try JSONEncoder().encode(old), forKey: "overlook.remoteKeyboardShortcuts")
            #expect(RemoteKeyboardShortcuts.load(for: second, from: defaults)[.paste] == (legacy == drop ? defaultPaste : legacy))
            #expect(RemoteKeyboardShortcuts.load(for: first, from: defaults)[.paste] == nil)
        }
        #expect(save(defaultPaste, .paste, second) == nil)
        #expect(RemoteKeyboardShortcuts.load(for: second, from: defaults)[.paste] == defaultPaste)
    }

    @MainActor
    @Test func keyboardReleaseEarlyDeliveryAndAll32ConnectionStates() {
        let suite = "Overlook.ReleaseKeyTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(KeyboardRelease.selected(in: defaults) == .controlShiftEscape)
        defaults.set("unrecognized", forKey: KeyboardRelease.preferenceKey)
        #expect(KeyboardRelease.selected(in: defaults) == .controlShiftEscape)
        for choice in KeyboardRelease.allCases {
            defaults.set(choice.rawValue, forKey: KeyboardRelease.preferenceKey)
            #expect(KeyboardRelease.selected(in: defaults) == choice)
        }
        #expect(KeyboardRelease.controlShiftEscape.label == "⌃⇧Esc")
        #expect(KeyboardRelease.controlShiftEscape.keyNames == "Control + Shift + Escape")
        #expect(KeyboardRelease.controlOptionEscape.keyNames == "Control + Option + Escape")
        #expect(KeyboardRelease.commandShiftEscape.keyNames == "Shift + Command + Escape")
        let binding = KeyboardRelease.controlOptionEscape
        func check(_ type: NSEvent.EventType, _ code: Int, _ flags: NSEvent.ModifierFlags,
                   held: Bool = false, _ expected: KeyboardRelease.Action, sourceLocation: SourceLocation = #_sourceLocation) {
            let actual = binding.action(type: type, keyCode: UInt16(code), flags: flags, wasHeld: held)
            #expect(actual == expected, sourceLocation: sourceLocation)
        }

        for key in [kVK_Command, kVK_RightCommand] {
            check(.flagsChanged, key, .command, .send(true))
            check(.keyDown, kVK_Space, .command, .send(true))
            check(.keyUp, kVK_Space, .command, held: true, .send(false))
            check(.flagsChanged, key, [], held: true, .send(false))
        }
        // Releasing one side while the other Command key remains down.
        check(.flagsChanged, kVK_RightCommand, .command, held: true, .send(false))
        for code in [kVK_Tab, kVK_ANSI_C, kVK_ANSI_V, kVK_ANSI_Q, kVK_ANSI_W] {
            check(.keyDown, code, .command, .send(true))
            check(.keyUp, code, [], held: true, .send(false))
        }
        check(.keyDown, kVK_ANSI_M, [.shift, .command], .send(true))
        check(.keyDown, kVK_ANSI_C, [.control, .command], .send(true))
        check(.keyDown, kVK_LeftArrow, [.control, .numericPad, .function], .send(true))
        check(.keyDown, kVK_RightArrow, .control, .send(true))
        check(.keyDown, kVK_Escape, [], .send(true))
        check(.keyDown, kVK_Escape, [.control, .option, .shift], .send(true))
        check(.keyDown, kVK_Escape, [.control, .option, .capsLock], .release)
        check(.keyDown, kVK_ANSI_A, [.control, .option], .send(true))
        check(.keyUp, kVK_Escape, [.control, .option], .send(false))
        check(.flagsChanged, kVK_Function, .function, .ignore)
        for choice in KeyboardRelease.allCases {
            for other in KeyboardRelease.allCases {
                let action = choice.action(type: .keyDown, keyCode: UInt16(kVK_Escape),
                                           flags: other.shortcut.modifiers, wasHeld: false)
                #expect(action == (choice == other ? .release : .send(true)))
            }
        }
        #expect(binding.label == "⌃⌥Esc")
        #expect(ExclusiveKeyboard.needsEarlyDelivery(.flagsChanged, flags: []))
        for modifier: CGEventFlags in [.maskCommand, .maskControl, .maskAlternate] {
            #expect(ExclusiveKeyboard.needsEarlyDelivery(.keyDown, flags: modifier))
            #expect(ExclusiveKeyboard.needsEarlyDelivery(.keyUp, flags: modifier))
        }
        #expect(!ExclusiveKeyboard.needsEarlyDelivery(.keyDown, flags: []))
        #expect(!ExclusiveKeyboard.needsEarlyDelivery(.keyDown, flags: .maskShift))
        #expect(!ExclusiveKeyboard.needsEarlyDelivery(.keyUp, flags: []))
        for bits in 0..<32 {
            let eligible = ExclusiveKeyboard.canControl(
                connected: bits & 1 != 0, connecting: bits & 2 != 0, stalled: bits & 4 != 0,
                viewOnly: bits & 8 != 0, inputReady: bits & 16 != 0
            )
            #expect(eligible == (bits == 17))
        }
    }
}
#elseif os(iOS) || os(visionOS)
import UIKit

/// Type-checks against UIKit's physical usage and modifiers, with no responder or KVM required.
struct KeyboardCaptureTests {
    @Test func uiKitHardwareKeyMappingAndClipboardCapture() {
        let v = KeyboardHID.keyCode(for: .keyboardV)!
        let leftCommand = KeyboardHID.keyCode(for: .keyboardLeftGUI)!
        let rightCommand = KeyboardHID.keyCode(for: .keyboardRightGUI)!
        let rightShift = KeyboardHID.keyCode(for: .keyboardRightShift)!
        let insert = KeyboardHID.keyCode(for: .keyboardInsert)!
        let escape = KeyboardHID.keyCode(for: .keyboardEscape)!
        #expect(v == 9 && leftCommand == 55 && rightCommand == 54 && rightShift == 60)
        let mappedKeys: [(UIKeyboardHIDUsage, String)] = [
            (.keyboardInsert, "Insert"), (.keyboardDeleteOrBackspace, "Backspace"),
            (.keyboardDeleteForward, "Delete"), (.keyboardRightArrow, "ArrowRight"),
            (.keyboardF12, "F12"), (.keyboardF13, "F13"),
            (.keypadEnter, "NumpadEnter"), (.keyboardNonUSBackslash, "IntlBackslash"),
        ]
        for (usage, name) in mappedKeys {
            #expect(KeyboardHID.keyCode(for: usage).flatMap(KeyboardHID.hidName(forKeyCode:)) == name)
        }
        #expect(KeyboardHID.keyCode(for: .keyboardErrorRollOver) == nil)
        #expect(RemoteKeyboardShortcut.isModifierKey(leftCommand))
        #expect(RemoteKeyboardShortcut.isModifierKey(rightShift))
        #expect(!RemoteKeyboardShortcut.isModifierKey(insert))
        #expect(RemoteKeyboardShortcut.keyName(for: v) == "V")
        #expect(KeyboardLayoutMapper.localLayout(forHIDName: "KeyK", unmodifiedCharacters: "e") == .colemak)
        #expect(KeyboardLayoutMapper.localLayout(forHIDName: "KeyK", unmodifiedCharacters: "k") == .qwertyUS)
        #expect(KeyboardLayoutMapper.localLayout(forHIDName: "KeyP", unmodifiedCharacters: ";") == .colemak)
        #expect(KeyboardLayoutMapper.localLayout(forHIDName: "KeyK", unmodifiedCharacters: "é") == nil)

        let shortcuts = RemoteKeyboardShortcuts()
        let chord: UIKeyModifierFlags = [.shift, .command]
        #expect(shortcuts.action(forKeyCode: v, modifiers: .command) == nil)
        #expect(shortcuts.action(forKeyCode: v, modifiers: chord.union(.alphaShift)) == .paste)
        #expect(RemoteKeyboardAction.ctrlAltDelete.remoteKeys == ["ControlLeft", "AltLeft", "Delete"])

        var capture = ClipboardShortcutCapture()
        func route(_ event: ClipboardShortcutCapture.Event, _ code: UInt16 = v,
                   flags: UIKeyModifierFlags = [], held: [UInt16] = [],
                   repeated: Bool = false, pasting: Bool = false) -> ClipboardShortcutCapture.Action {
            capture.action(event: event, keyCode: code, flags: flags, isRepeat: repeated,
                           held: held, shortcuts: shortcuts, isPasting: pasting)
        }
        #expect(route(.keyDown, flags: chord, held: [leftCommand, rightCommand, rightShift])
                == .paste(release: [rightShift, rightCommand, leftCommand]))
        #expect(route(.keyDown, flags: chord, repeated: true) == .consume)
        #expect(route(.keyUp) == .consume)
        #expect(route(.flagsChanged, rightCommand, flags: chord) == .consume)
        #expect(capture.resumeModifiers(flags: chord) == [leftCommand, rightShift])
        #expect(route(.keyDown, escape, pasting: true) == .cancelPaste)
        #expect(route(.keyDown, escape, repeated: true) == .consume)
        #expect(route(.keyUp, escape) == .consume)
    }
}
#endif
