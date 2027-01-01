import Foundation
#if os(macOS)
import Carbon
#elseif os(iOS) || os(visionOS)
import UIKit
#endif

public struct HIDKeyStroke: Equatable, Hashable, Sendable {
    public let key: String
    public let shift: Bool
    public let option: Bool

    public init(key: String, shift: Bool = false, option: Bool = false) {
        self.key = key
        self.shift = shift
        self.option = option
    }

    public var keys: [String] {
        var keys: [String] = []
        if option { keys.append("AltRight") }
        if shift { keys.append("ShiftLeft") }
        keys.append(key)
        return keys
    }
}

public enum KeyboardLayoutMapper {
    /// Standard US Colemak physical-key bijection relative to US QWERTY:
    /// E→F, R→P, T→G, Y→J, U→L, I→U, O→Y, P→;, S→R, D→S, F→T, G→D, J→N, K→E, L→I, ;→O, N→K.
    private static let colemakPhysicalToQWERTY: [String: String] = [
        "KeyE": "KeyF",
        "KeyR": "KeyP",
        "KeyT": "KeyG",
        "KeyY": "KeyJ",
        "KeyU": "KeyL",
        "KeyI": "KeyU",
        "KeyO": "KeyY",
        "KeyP": "Semicolon",
        "KeyS": "KeyR",
        "KeyD": "KeyS",
        "KeyF": "KeyT",
        "KeyG": "KeyD",
        "KeyJ": "KeyN",
        "KeyK": "KeyE",
        "KeyL": "KeyI",
        "Semicolon": "KeyO",
        "KeyN": "KeyK",
    ]

    private static let qwertyToColemakPhysical: [String: String] = Dictionary(
        uniqueKeysWithValues: colemakPhysicalToQWERTY.map { ($0.value, $0.key) }
    )

    // PolishColemakCapital uses Option with the Colemak letter (X for ź).
    private static let polishStrokes: [Character: HIDKeyStroke] = {
        var strokes: [Character: HIDKeyStroke] = [:]
        for (letter, base) in zip("ąćęłńóśźż", "ACELNOSXZ") {
            let key = qwertyToColemakPhysical["Key\(base)"] ?? "Key\(base)"
            strokes[letter] = HIDKeyStroke(key: key, option: true)
            strokes[Character(letter.uppercased())] = HIDKeyStroke(key: key, shift: true, option: true)
        }
        return strokes
    }()

    private static let qwertyCharToStroke: [Character: HIDKeyStroke] = {
        var map: [Character: HIDKeyStroke] = [
            " ": HIDKeyStroke(key: "Space", shift: false),
            "\t": HIDKeyStroke(key: "Tab", shift: false),
            "\n": HIDKeyStroke(key: "Enter", shift: false),
        ]
        for scalarValue in UInt32(97)...122 {
            let lower = Character(UnicodeScalar(scalarValue)!)
            let upper = Character(UnicodeScalar(scalarValue - 32)!)
            let hidKey = "Key\(upper)"
            map[lower] = HIDKeyStroke(key: hidKey, shift: false)
            map[upper] = HIDKeyStroke(key: hidKey, shift: true)
        }
        let pairs: [(Character, Character, String)] = [
            ("1", "!", "Digit1"), ("2", "@", "Digit2"), ("3", "#", "Digit3"),
            ("4", "$", "Digit4"), ("5", "%", "Digit5"), ("6", "^", "Digit6"),
            ("7", "&", "Digit7"), ("8", "*", "Digit8"), ("9", "(", "Digit9"),
            ("0", ")", "Digit0"), ("`", "~", "Backquote"), ("-", "_", "Minus"),
            ("=", "+", "Equal"), ("[", "{", "BracketLeft"), ("]", "}", "BracketRight"),
            ("\\", "|", "Backslash"), (";", ":", "Semicolon"), ("'", "\"", "Quote"),
            (",", "<", "Comma"), (".", ">", "Period"), ("/", "?", "Slash"),
        ]
        for (unshifted, shifted, hidKey) in pairs {
            map[unshifted] = HIDKeyStroke(key: hidKey, shift: false)
            map[shifted] = HIDKeyStroke(key: hidKey, shift: true)
        }
        return map
    }()

    private static let qwertyStrokeToChar: [HIDKeyStroke: Character] = Dictionary(
        uniqueKeysWithValues: qwertyCharToStroke.map { ($0.value, $0.key) }
    )

    @MainActor
    public static func detectSystemLocalLayout() -> KeyboardLayoutKind {
        #if os(macOS)
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else {
            return .qwertyUS
        }
        for property in [kTISPropertyInputSourceID, kTISPropertyLocalizedName] {
            guard let pointer = TISGetInputSourceProperty(source, property) else { continue }
            let value = Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
            if value.localizedCaseInsensitiveContains("colemak") {
                if value.localizedCaseInsensitiveContains("polish") || value.localizedCaseInsensitiveContains("colemak-pl") {
                    return .colemakPL
                }
                return .colemak
            }
        }
        #endif
        return .qwertyUS
    }

    public static func hidStroke(for character: Character, layout: KeyboardLayoutKind) -> HIDKeyStroke? {
        if layout == .colemakPL, let stroke = polishStrokes[character] { return stroke }
        guard let qwertyStroke = qwertyCharToStroke[character] else { return nil }
        switch layout {
        case .qwertyUS:
            return qwertyStroke
        case .colemak, .colemakPL:
            let physicalKey = qwertyToColemakPhysical[qwertyStroke.key] ?? qwertyStroke.key
            return HIDKeyStroke(key: physicalKey, shift: qwertyStroke.shift)
        case .deviceKeymap:
            return nil
        }
    }

    public static func hidStrokes(for text: String, layout: KeyboardLayoutKind) -> [HIDKeyStroke]? {
        var strokes: [HIDKeyStroke] = []
        strokes.reserveCapacity(text.count)
        for character in text {
            guard let stroke = hidStroke(for: character, layout: layout) else { return nil }
            strokes.append(stroke)
        }
        return strokes
    }

    public static func hidPrintPayload(for text: String, remoteKeymap: String?) -> (text: String, keymap: String?) {
        let layout = KeyboardLayoutKind(identifier: remoteKeymap)
        guard layout == .colemak || layout == .colemakPL else {
            return (text, remoteKeymap)
        }
        var mapped = String()
        mapped.reserveCapacity(text.count)
        for character in text {
            if let colemakStroke = hidStroke(for: character, layout: .colemak),
               let qwertyChar = qwertyStrokeToChar[colemakStroke] {
                mapped.append(qwertyChar)
            } else {
                mapped.append(character)
            }
        }
        return (mapped, KeyboardLayoutKind.qwertyUS.identifier)
    }

    public static func liveHIDKeyName(
        forMacKeyCode keyCode: UInt16,
        physicalHIDKey: String,
        localLayout: KeyboardLayoutKind,
        remoteLayout: KeyboardLayoutKind
    ) -> String {
        liveHIDKeyName(physicalHIDKey: physicalHIDKey, localLayout: localLayout, remoteLayout: remoteLayout)
    }

    public static func liveHIDKeyName(
        physicalHIDKey: String,
        localLayout: KeyboardLayoutKind,
        remoteLayout: KeyboardLayoutKind
    ) -> String {
        guard localLayout != remoteLayout else { return physicalHIDKey }
        switch (localLayout, remoteLayout) {
        case (.colemak, .qwertyUS), (.colemakPL, .qwertyUS):
            return colemakPhysicalToQWERTY[physicalHIDKey] ?? physicalHIDKey
        case (.qwertyUS, .colemak), (.qwertyUS, .colemakPL):
            return qwertyToColemakPhysical[physicalHIDKey] ?? physicalHIDKey
        default:
            return physicalHIDKey
        }
    }

    #if os(iOS) || os(visionOS)
    public static func unshiftedUSCharacter(forHIDName name: String) -> Character? {
        qwertyStrokeToChar[HIDKeyStroke(key: name)]
    }

    /// UIKit exposes characters per event, not the current hardware layout. Recognize the
    /// supported layouts when a remappable key's character distinguishes between them.
    public static func localLayout(forHIDName name: String, unmodifiedCharacters: String) -> KeyboardLayoutKind? {
        guard let mapped = colemakPhysicalToQWERTY[name] else { return nil }
        let characters = unmodifiedCharacters.lowercased()
        if let character = unshiftedUSCharacter(forHIDName: mapped), characters == String(character) {
            return .colemak
        }
        if let character = unshiftedUSCharacter(forHIDName: name), characters == String(character) {
            return .qwertyUS
        }
        // If neither supported layout fits, preserve the original physical key.
        return nil
    }
    #endif
}

public enum KeyboardHID {
    private static let macKeyCodeToGLKVMKey: [UInt16: String] = [
        0: "KeyA", 11: "KeyB", 8: "KeyC", 2: "KeyD", 14: "KeyE", 3: "KeyF", 5: "KeyG",
        4: "KeyH", 34: "KeyI", 38: "KeyJ", 40: "KeyK", 37: "KeyL", 46: "KeyM", 45: "KeyN",
        31: "KeyO", 35: "KeyP", 12: "KeyQ", 15: "KeyR", 1: "KeyS", 17: "KeyT", 32: "KeyU",
        9: "KeyV", 13: "KeyW", 7: "KeyX", 16: "KeyY", 6: "KeyZ",
        18: "Digit1", 19: "Digit2", 20: "Digit3", 21: "Digit4", 23: "Digit5",
        22: "Digit6", 26: "Digit7", 28: "Digit8", 25: "Digit9", 29: "Digit0",
        50: "Backquote", 27: "Minus", 24: "Equal", 33: "BracketLeft", 30: "BracketRight",
        41: "Semicolon", 39: "Quote", 42: "Backslash", 43: "Comma", 47: "Period", 44: "Slash",
        49: "Space", 48: "Tab", 36: "Enter", 51: "Backspace", 53: "Escape",
        82: "Numpad0", 83: "Numpad1", 84: "Numpad2", 85: "Numpad3", 86: "Numpad4",
        87: "Numpad5", 88: "Numpad6", 89: "Numpad7", 91: "Numpad8", 92: "Numpad9",
        65: "NumpadDecimal", 67: "NumpadMultiply", 69: "NumpadAdd", 78: "NumpadSubtract",
        75: "NumpadDivide", 76: "NumpadEnter", 81: "NumpadEqual",
        114: "Help", 115: "Home", 119: "End", 116: "PageUp", 121: "PageDown", 117: "Delete",
        123: "ArrowLeft", 124: "ArrowRight", 125: "ArrowDown", 126: "ArrowUp",
        55: "MetaLeft", 54: "MetaRight", 56: "ShiftLeft", 60: "ShiftRight",
        58: "AltLeft", 61: "AltRight", 59: "ControlLeft", 62: "ControlRight", 57: "CapsLock",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7",
        100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
        105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17",
    ]

    private static let glkvmKeyToMacKeyCode: [String: UInt16] = Dictionary(
        uniqueKeysWithValues: macKeyCodeToGLKVMKey.map { ($0.value, $0.key) }
    )

    public static func macKeyCode(forHIDName name: String) -> UInt16? { glkvmKeyToMacKeyCode[name] }

    public static func hidName(forKeyCode code: UInt16) -> String? {
        #if os(iOS) || os(visionOS)
        if code >= hidOnlyKeyCodeBase { return hidUsageNames[code - hidOnlyKeyCodeBase] }
        #endif
        return macKeyCodeToGLKVMKey[code]
    }

    public static func modifier(forKeyCode code: UInt16) -> KeyboardModifierFlags? {
        switch hidName(forKeyCode: code) {
        case "MetaLeft", "MetaRight": return .command
        case "ShiftLeft", "ShiftRight": return .shift
        case "AltLeft", "AltRight": return .option
        case "ControlLeft", "ControlRight": return .control
        default: return nil
        }
    }

    #if os(iOS) || os(visionOS)
    /// Existing shortcut preferences and the WebRTC wire format use Mac virtual key codes.
    /// Preserve those codes where possible and keep iPad-only usages outside their range.
    private static let hidOnlyKeyCodeBase: UInt16 = 0x100

    public static func keyCode(for usage: UIKeyboardHIDUsage) -> UInt16? {
        guard let raw = UInt16(exactly: usage.rawValue), let name = hidUsageNames[raw] else { return nil }
        return macKeyCode(forHIDName: name) ?? hidOnlyKeyCodeBase + raw
    }

    private static let hidUsageNames: [UInt16: String] = {
        // USB HID Keyboard/Keypad page, as reported by UIKey.keyCode.
        var names: [UInt16: String] = [
            0x28: "Enter", 0x29: "Escape", 0x2A: "Backspace", 0x2B: "Tab", 0x2C: "Space",
            0x2D: "Minus", 0x2E: "Equal", 0x2F: "BracketLeft", 0x30: "BracketRight",
            0x31: "Backslash", 0x32: "Backslash", 0x33: "Semicolon", 0x34: "Quote", 0x35: "Backquote",
            0x36: "Comma", 0x37: "Period", 0x38: "Slash", 0x39: "CapsLock",
            0x46: "PrintScreen", 0x47: "ScrollLock", 0x48: "Pause", 0x49: "Insert", 0x4A: "Home",
            0x4B: "PageUp", 0x4C: "Delete", 0x4D: "End", 0x4E: "PageDown", 0x4F: "ArrowRight",
            0x50: "ArrowLeft", 0x51: "ArrowDown", 0x52: "ArrowUp", 0x53: "NumLock",
            0x54: "NumpadDivide", 0x55: "NumpadMultiply", 0x56: "NumpadSubtract", 0x57: "NumpadAdd",
            0x58: "NumpadEnter", 0x62: "Numpad0", 0x63: "NumpadDecimal", 0x64: "IntlBackslash",
            0x65: "ContextMenu", 0x67: "NumpadEqual", 0x75: "Help", 0x85: "NumpadComma",
            0x87: "IntlRo", 0x89: "IntlYen", 0x8A: "Convert", 0x8B: "NonConvert", 0x90: "Lang1", 0x91: "Lang2",
            0xE0: "ControlLeft", 0xE1: "ShiftLeft", 0xE2: "AltLeft", 0xE3: "MetaLeft",
            0xE4: "ControlRight", 0xE5: "ShiftRight", 0xE6: "AltRight", 0xE7: "MetaRight",
        ]
        for (index, letter) in "ABCDEFGHIJKLMNOPQRSTUVWXYZ".enumerated() { names[0x04 + UInt16(index)] = "Key\(letter)" }
        for (index, digit) in "1234567890".enumerated() { names[0x1E + UInt16(index)] = "Digit\(digit)" }
        for index in UInt16(0)..<12 {
            names[0x3A + index] = "F\(index + 1)"
            names[0x68 + index] = "F\(index + 13)"
        }
        for index in UInt16(0)..<9 { names[0x59 + index] = "Numpad\(index + 1)" }
        return names
    }()
    #endif
}
