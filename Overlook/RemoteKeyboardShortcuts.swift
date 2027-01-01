import Foundation
#if os(macOS)
import AppKit
import Carbon

typealias KeyboardModifierFlags = NSEvent.ModifierFlags
#elseif os(iOS)
import UIKit

typealias KeyboardModifierFlags = UIKeyModifierFlags

extension KeyboardModifierFlags {
    static var option: Self { .alternate }
}
#endif

/// Actions that send keys to the remote computer from a local shortcut while keyboard
/// capture is active, for keys a Mac keyboard cannot produce or that macOS intercepts.
enum RemoteKeyboardAction: String, CaseIterable, Identifiable {
    case insert
    case ctrlAltDelete
    case paste
    case copyScreenText

    var id: String { rawValue }

    var title: String {
        switch self {
        case .insert: return "Insert"
        case .ctrlAltDelete: return "Ctrl+Alt+Delete"
        #if os(macOS)
        case .paste: return "Type Mac Clipboard on Remote"
        case .copyScreenText: return "Copy Screen Text to Mac…"
        #elseif os(iOS)
        case .paste: return "Type iPad Clipboard on Remote"
        case .copyScreenText: return "Copy Screen Text to iPad…"
        #endif
        }
    }

    /// Only paste is enabled by default. Insert and Ctrl+Alt+Delete have no default, so no
    /// combination that already reaches the remote (such as ⌘= for zoom) is taken away.
    var defaultShortcut: RemoteKeyboardShortcut? {
        switch self {
        case .insert, .ctrlAltDelete, .copyScreenText:
            return nil
        case .paste:
            #if os(macOS)
            return RemoteKeyboardShortcut(keyCode: UInt16(kVK_ANSI_V), modifiers: [.command, .shift])
            #elseif os(iOS)
            return KeyboardHID.keyCode(for: .keyboardV).map {
                RemoteKeyboardShortcut(keyCode: $0, modifiers: [.command, .shift])
            }
            #endif
        }
    }

    var isClipboardAction: Bool { self == .paste || self == .copyScreenText }

    /// HID key names pressed in this order and released in reverse. Empty for paste, which
    /// types the clipboard through the device's text API instead.
    var remoteKeys: [String] {
        switch self {
        case .insert: return ["Insert"]
        case .ctrlAltDelete: return ["ControlLeft", "AltLeft", "Delete"]
        case .paste, .copyScreenText: return []
        }
    }
}

/// A local shortcut: a physical key (layout independent) plus the exact modifiers.
struct RemoteKeyboardShortcut: Codable, Hashable {
    static let relevantModifiers: KeyboardModifierFlags = [.control, .option, .shift, .command]

    let keyCode: UInt16
    private let modifierFlags: UInt

    init(keyCode: UInt16, modifiers: KeyboardModifierFlags) {
        self.keyCode = keyCode
        self.modifierFlags = UInt(modifiers.intersection(Self.relevantModifiers).rawValue)
    }

    var modifiers: KeyboardModifierFlags {
        #if os(macOS)
        KeyboardModifierFlags(rawValue: modifierFlags).intersection(Self.relevantModifiers)
        #elseif os(iOS)
        KeyboardModifierFlags(rawValue: Int(bitPattern: modifierFlags)).intersection(Self.relevantModifiers)
        #endif
    }

    func matches(keyCode: UInt16, modifiers: KeyboardModifierFlags) -> Bool {
        self.keyCode == keyCode && self.modifiers == modifiers.intersection(Self.relevantModifiers)
    }

    var displayString: String {
        var result = ""
        if modifiers.contains(.control) { result += "⌃" }
        if modifiers.contains(.option) { result += "⌥" }
        if modifiers.contains(.shift) { result += "⇧" }
        if modifiers.contains(.command) { result += "⌘" }
        return result + Self.keyName(for: keyCode)
    }

    static func isModifierKey(_ keyCode: UInt16) -> Bool {
        if KeyboardHID.modifier(forKeyCode: keyCode) != nil || KeyboardHID.hidName(forKeyCode: keyCode) == "CapsLock" { return true }
        #if os(macOS)
        return keyCode == UInt16(kVK_Function)
        #else
        return false
        #endif
    }

    #if os(iOS)
    @MainActor
    init?(key: UIKey) {
        guard let code = KeyboardHID.keyCode(for: key.keyCode), !Self.isModifierKey(code) else { return nil }
        self.init(keyCode: code, modifiers: key.modifierFlags)
    }
    #endif

    /// The key's label on the current keyboard layout, e.g. `´` or `=` for the same key.
    static func keyName(for keyCode: UInt16) -> String {
        #if os(macOS)
        switch Int(keyCode) {
        case kVK_Delete: return "⌫"
        case kVK_ForwardDelete: return "⌦"
        case kVK_Return: return "↩"
        case kVK_ANSI_KeypadEnter: return "⌤"
        case kVK_Tab: return "⇥"
        case kVK_Space: return "Space"
        case kVK_Escape: return "⎋"
        case kVK_LeftArrow: return "←"
        case kVK_RightArrow: return "→"
        case kVK_DownArrow: return "↓"
        case kVK_UpArrow: return "↑"
        case kVK_Home: return "↖"
        case kVK_End: return "↘"
        case kVK_PageUp: return "⇞"
        case kVK_PageDown: return "⇟"
        case kVK_Help: return "Help"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        case kVK_F13: return "F13"
        case kVK_F14: return "F14"
        case kVK_F15: return "F15"
        case kVK_F16: return "F16"
        case kVK_F17: return "F17"
        case kVK_F18: return "F18"
        case kVK_F19: return "F19"
        case kVK_F20: return "F20"
        default:
            break
        }
        if let character = layoutCharacter(for: keyCode), !character.isEmpty {
            return character.uppercased()
        }
        #elseif os(iOS)
        if let name = KeyboardHID.hidName(forKeyCode: keyCode) {
            switch name {
            case "Backspace": return "⌫"
            case "Delete": return "⌦"
            case "Enter": return "↩"
            case "NumpadEnter": return "⌤"
            case "Tab": return "⇥"
            case "Space": return "Space"
            case "Escape": return "⎋"
            case "ArrowLeft": return "←"
            case "ArrowRight": return "→"
            case "ArrowDown": return "↓"
            case "ArrowUp": return "↑"
            case "Home": return "↖"
            case "End": return "↘"
            case "PageUp": return "⇞"
            case "PageDown": return "⇟"
            default: return KeyboardLayoutMapper.unshiftedUSCharacter(forHIDName: name).map { String($0).uppercased() } ?? name
            }
        }
        #endif
        return "Key \(keyCode)"
    }

    #if os(macOS)
    private static func layoutCharacter(for keyCode: UInt16) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
                ?? TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let layoutPointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let layoutData = Unmanaged<CFData>.fromOpaque(layoutPointer).takeUnretainedValue() as Data
        return layoutData.withUnsafeBytes { buffer -> String? in
            guard let layout = buffer.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            var deadKeyState: UInt32 = 0
            let maxLength = 4
            var length = 0
            var characters = [UniChar](repeating: 0, count: maxLength)
            let status = UCKeyTranslate(
                layout,
                keyCode,
                UInt16(kUCKeyActionDisplay),
                0,
                UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysMask),
                &deadKeyState,
                maxLength,
                &length,
                &characters
            )
            guard status == noErr, length > 0 else { return nil }
            let string = String(utf16CodeUnits: characters, count: length)
            return string.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        }
    }
    #endif
}

/// Standard key actions are shared. Clipboard actions belong to a saved host and port.
struct RemoteKeyboardShortcuts: Equatable {
    private static let globalKey = "overlook.remoteKeyboardShortcuts"
    private static let connectionPrefix = "overlook.clipboard.connection.v1."
    private typealias Stored = [String: RemoteKeyboardShortcut?]
    private var overrides: [RemoteKeyboardAction: RemoteKeyboardShortcut?] = [:]

    static func connectionKey(_ address: String) -> String { connectionPrefix + address.lowercased() }

    subscript(action: RemoteKeyboardAction) -> RemoteKeyboardShortcut? {
        if let override = overrides[action] { return override }
        return action.defaultShortcut
    }

    func action(forKeyCode keyCode: UInt16, modifiers: KeyboardModifierFlags) -> RemoteKeyboardAction? {
        RemoteKeyboardAction.allCases.first {
            #if os(macOS)
            // AppKit sets Function on arrows and function keys even when Fn is not pressed.
            if $0.isClipboardAction, modifiers.contains(.function), !Self.isFunctionKey(keyCode) { return false }
            #endif
            return self[$0]?.matches(keyCode: keyCode, modifiers: modifiers) == true
        }
    }

    #if os(macOS)
    private static func isFunctionKey(_ code: UInt16) -> Bool {
        switch Int(code) {
        case kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9,
             kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17,
             kVK_F18, kVK_F19, kVK_F20, kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
             kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete, kVK_Help: return true
        default: return false
        }
    }

    #endif

    func validationError(for shortcut: RemoteKeyboardShortcut, action: RemoteKeyboardAction) -> String? {
        let modifiers = shortcut.modifiers
        if modifiers.intersection([.command, .control, .option]).isEmpty {
            return "Use Command, Control or Option in the shortcut."
        }
        if !action.isClipboardAction, shortcut == RemoteKeyboardAction.paste.defaultShortcut {
            return "\(shortcut.displayString) is the default clipboard shortcut for new connections."
        }
        if let reason = Self.reservedReason(for: shortcut) {
            return "\(shortcut.displayString) is reserved \(reason)."
        }
        if let other = RemoteKeyboardAction.allCases.first(where: { $0 != action && self[$0] == shortcut }) {
            return "\(shortcut.displayString) is already used for \(other.title)."
        }
        return nil
    }

    private static func reservedReason(for shortcut: RemoteKeyboardShortcut) -> String? {
        let key = KeyboardHID.hidName(forKeyCode: shortcut.keyCode)
        let modifiers = shortcut.modifiers
        if key == "KeyC" || key == "KeyV" || key == "KeyX",
           modifiers == .command || modifiers == .control || modifiers == [.control, .shift] {
            return "for the remote clipboard"
        }
        if key == "KeyV", modifiers == [.control, .command] { return "for remote clipboard history" }
        #if os(macOS)
        if key == "Escape" { return "for Escape or returning control to this Mac" }
        if modifiers == .command, ["KeyQ", "KeyW", "Comma", "KeyH", "KeyM"].contains(key ?? "") {
            return "by the app"
        }
        if modifiers == [.command, .control], key == "KeyC" { return "for clean view" }
        if modifiers == [.command, .shift] {
            if key == "KeyM" || RemoteKeyboardShortcut.keyName(for: shortcut.keyCode) == "M" {
                return "for view-only mode"
            }
            if RemoteKeyboardShortcut.keyName(for: shortcut.keyCode) == "R" { return "for scanning devices" }
        }
        #elseif os(iOS)
        if key == "Escape" { return "for Escape" }
        #endif
        return nil
    }

    private static func stored(_ key: String, in defaults: UserDefaults) -> Stored {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode(Stored.self, from: data)) ?? [:]
    }

    static func load(for connection: String? = nil, from defaults: UserDefaults = .standard) -> Self {
        let global = stored(globalKey, in: defaults)
        let local = connection.map { stored(connectionKey($0), in: defaults) } ?? [:]
        var result = Self()
        for action in RemoteKeyboardAction.allCases {
            // Preserve explicit disabled or customized legacy paste bindings when compatible.
            // Legacy plain Command-V gives way to native remote paste in both capture modes.
            let entry = action.isClipboardAction ? local[action.rawValue] ?? global[action.rawValue] : global[action.rawValue]
            guard let shortcut = entry else { continue }
            if let shortcut, result.validationError(for: shortcut, action: action) != nil { continue }
            result.overrides[action] = .some(shortcut)
        }
        return result
    }

    static func save(_ shortcut: RemoteKeyboardShortcut?, for action: RemoteKeyboardAction, connection: String?,
                     in defaults: UserDefaults = .standard) -> String? {
        let current = load(for: connection, from: defaults)
        if let shortcut, let error = current.validationError(for: shortcut, action: action) { return error }
        let key: String
        if action.isClipboardAction {
            guard let connection else { return "Select a connection to set its clipboard shortcuts." }
            key = connectionKey(connection)
        } else {
            // Global key actions must also be distinct from transfers saved on other devices.
            if let shortcut {
                if let error = load(from: defaults).validationError(for: shortcut, action: action) { return error }
                for name in defaults.dictionaryRepresentation().keys where name.hasPrefix(connectionPrefix) {
                    let bindings = load(for: String(name.dropFirst(connectionPrefix.count)), from: defaults)
                    if let error = bindings.validationError(for: shortcut, action: action) { return error }
                }
            }
            key = globalKey
        }
        var values = stored(key, in: defaults)
        values[action.rawValue] = .some(shortcut)
        guard let data = try? JSONEncoder().encode(values) else { return "Could not save this shortcut." }
        defaults.set(data, forKey: key)
        return nil
    }
}

enum KeyboardLayoutKind: Equatable, Hashable, Sendable {
    case qwertyUS
    case colemak
    case deviceKeymap(String)

    init(identifier: String?) {
        let trimmed = identifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch trimmed.lowercased() {
        case "", "en-us":
            self = .qwertyUS
        case "colemak", "en-us-colemak":
            self = .colemak
        default:
            self = .deviceKeymap(trimmed)
        }
    }

    var identifier: String {
        switch self {
        case .qwertyUS: "en-us"
        case .colemak: "colemak"
        case .deviceKeymap(let keymap): keymap
        }
    }

    var displayName: String {
        switch self {
        case .qwertyUS: "QWERTY (en-us)"
        case .colemak: "Colemak (US)"
        case .deviceKeymap(let keymap): keymap
        }
    }
}

enum LocalKeyboardLayout: String, CaseIterable, Identifiable, Sendable {
    case automatic
    case qwertyUS = "en-us"
    case colemak

    static let preferenceKey = "overlook.localKeyboardLayout"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .automatic: "Automatic (System)"
        case .qwertyUS: KeyboardLayoutKind.qwertyUS.displayName
        case .colemak: KeyboardLayoutKind.colemak.displayName
        }
    }

    static func selected(in defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .automatic
    }

    @MainActor
    func resolvedLayout() -> KeyboardLayoutKind {
        switch self {
        case .automatic: KeyboardLayoutMapper.detectSystemLocalLayout()
        case .qwertyUS: .qwertyUS
        case .colemak: .colemak
        }
    }
}

struct HIDKeyStroke: Equatable, Hashable, Sendable {
    let key: String
    let shift: Bool

    init(key: String, shift: Bool = false) {
        self.key = key
        self.shift = shift
    }
}

enum KeyboardLayoutMapper {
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
    static func detectSystemLocalLayout() -> KeyboardLayoutKind {
        #if os(macOS)
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else {
            return .qwertyUS
        }
        for property in [kTISPropertyInputSourceID, kTISPropertyLocalizedName] {
            guard let pointer = TISGetInputSourceProperty(source, property) else { continue }
            let value = Unmanaged<CFString>.fromOpaque(pointer).takeUnretainedValue() as String
            if value.localizedCaseInsensitiveContains("colemak") {
                return .colemak
            }
        }
        #endif
        return .qwertyUS
    }

    static func hidStroke(for character: Character, layout: KeyboardLayoutKind) -> HIDKeyStroke? {
        guard let qwertyStroke = qwertyCharToStroke[character] else { return nil }
        switch layout {
        case .qwertyUS:
            return qwertyStroke
        case .colemak:
            let physicalKey = qwertyToColemakPhysical[qwertyStroke.key] ?? qwertyStroke.key
            return HIDKeyStroke(key: physicalKey, shift: qwertyStroke.shift)
        case .deviceKeymap:
            return nil
        }
    }

    static func hidStrokes(for text: String, layout: KeyboardLayoutKind) -> [HIDKeyStroke]? {
        var strokes: [HIDKeyStroke] = []
        strokes.reserveCapacity(text.count)
        for character in text {
            guard let stroke = hidStroke(for: character, layout: layout) else { return nil }
            strokes.append(stroke)
        }
        return strokes
    }

    static func hidPrintPayload(for text: String, remoteKeymap: String?) -> (text: String, keymap: String?) {
        guard let remoteKeymap, KeyboardLayoutKind(identifier: remoteKeymap) == .colemak else {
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

    static func liveHIDKeyName(
        forMacKeyCode keyCode: UInt16,
        physicalHIDKey: String,
        localLayout: KeyboardLayoutKind,
        remoteLayout: KeyboardLayoutKind
    ) -> String {
        liveHIDKeyName(physicalHIDKey: physicalHIDKey, localLayout: localLayout, remoteLayout: remoteLayout)
    }

    static func liveHIDKeyName(
        physicalHIDKey: String,
        localLayout: KeyboardLayoutKind,
        remoteLayout: KeyboardLayoutKind
    ) -> String {
        guard localLayout != remoteLayout else { return physicalHIDKey }
        switch (localLayout, remoteLayout) {
        case (.colemak, .qwertyUS):
            return colemakPhysicalToQWERTY[physicalHIDKey] ?? physicalHIDKey
        case (.qwertyUS, .colemak):
            return qwertyToColemakPhysical[physicalHIDKey] ?? physicalHIDKey
        default:
            return physicalHIDKey
        }
    }

    #if os(iOS)
    static func unshiftedUSCharacter(forHIDName name: String) -> Character? {
        qwertyStrokeToChar[HIDKeyStroke(key: name)]
    }

    /// UIKit exposes characters per event, not the current hardware layout. Recognize the
    /// supported layouts when a remappable key's character distinguishes between them.
    static func localLayout(forHIDName name: String, unmodifiedCharacters: String) -> KeyboardLayoutKind? {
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

enum KeyboardHID {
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

    static func macKeyCode(forHIDName name: String) -> UInt16? { glkvmKeyToMacKeyCode[name] }

    static func hidName(forKeyCode code: UInt16) -> String? {
        #if os(iOS)
        if code >= hidOnlyKeyCodeBase { return hidUsageNames[code - hidOnlyKeyCodeBase] }
        #endif
        return macKeyCodeToGLKVMKey[code]
    }

    static func modifier(forKeyCode code: UInt16) -> KeyboardModifierFlags? {
        switch hidName(forKeyCode: code) {
        case "MetaLeft", "MetaRight": return .command
        case "ShiftLeft", "ShiftRight": return .shift
        case "AltLeft", "AltRight": return .option
        case "ControlLeft", "ControlRight": return .control
        default: return nil
        }
    }

    #if os(iOS)
    /// Existing shortcut preferences and the WebRTC wire format use Mac virtual key codes.
    /// Preserve those codes where possible and keep iPad-only usages outside their range.
    private static let hidOnlyKeyCodeBase: UInt16 = 0x100

    static func keyCode(for usage: UIKeyboardHIDUsage) -> UInt16? {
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
