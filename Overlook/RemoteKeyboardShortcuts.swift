import AppKit
import Carbon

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
        case .paste: return "Type Mac Clipboard on Remote"
        case .copyScreenText: return "Copy Screen Text to Mac…"
        }
    }

    /// Only paste is enabled by default. Insert and Ctrl+Alt+Delete have no default, so no
    /// combination that already reaches the remote (such as ⌘= for zoom) is taken away.
    var defaultShortcut: RemoteKeyboardShortcut? {
        switch self {
        case .insert, .ctrlAltDelete, .copyScreenText:
            return nil
        case .paste:
            return RemoteKeyboardShortcut(keyCode: UInt16(kVK_ANSI_V), modifiers: [.command, .shift])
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
    static let relevantModifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command]

    let keyCode: UInt16
    private let modifierFlags: UInt

    init(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        self.keyCode = keyCode
        self.modifierFlags = modifiers.intersection(Self.relevantModifiers).rawValue
    }

    var modifiers: NSEvent.ModifierFlags {
        NSEvent.ModifierFlags(rawValue: modifierFlags).intersection(Self.relevantModifiers)
    }

    func matches(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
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
        switch Int(keyCode) {
        case kVK_Command, kVK_RightCommand, kVK_Shift, kVK_RightShift, kVK_Option, kVK_RightOption,
             kVK_Control, kVK_RightControl, kVK_CapsLock, kVK_Function:
            return true
        default:
            return false
        }
    }

    /// The key's label on the current keyboard layout, e.g. `´` or `=` for the same key.
    static func keyName(for keyCode: UInt16) -> String {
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
        return "Key \(keyCode)"
    }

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

    func action(forKeyCode keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> RemoteKeyboardAction? {
        RemoteKeyboardAction.allCases.first {
            // AppKit sets Function on arrows and function keys even when Fn is not pressed.
            (!$0.isClipboardAction || !modifiers.contains(.function) || Self.isFunctionKey(keyCode)) &&
                self[$0]?.matches(keyCode: keyCode, modifiers: modifiers) == true
        }
    }

    private static func isFunctionKey(_ code: UInt16) -> Bool {
        switch Int(code) {
        case kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9,
             kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17,
             kVK_F18, kVK_F19, kVK_F20, kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
             kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete, kVK_Help: return true
        default: return false
        }
    }

    func validationError(for shortcut: RemoteKeyboardShortcut, action: RemoteKeyboardAction) -> String? {
        let modifiers = shortcut.modifiers
        if modifiers.intersection([.command, .control, .option]).isEmpty {
            return "Use Command, Control or Option in the shortcut."
        }
        if !action.isClipboardAction, shortcut == RemoteKeyboardAction.paste.defaultShortcut {
            return "\(shortcut.displayString) is the default Mac clipboard shortcut for new connections."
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
        let keyCode = Int(shortcut.keyCode)
        let modifiers = shortcut.modifiers
        if [kVK_ANSI_C, kVK_ANSI_V, kVK_ANSI_X].contains(keyCode),
           modifiers == .command || modifiers == .control || modifiers == [.control, .shift] {
            return "for the remote clipboard"
        }
        if keyCode == kVK_ANSI_V, modifiers == [.control, .command] { return "for remote clipboard history" }
        if keyCode == kVK_Escape { return "for Escape or returning control to this Mac" }
        if modifiers == .command, [kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_Comma, kVK_ANSI_H, kVK_ANSI_M].contains(keyCode) {
            return "by the app"
        }
        if modifiers == [.command, .control], keyCode == kVK_ANSI_C { return "for clean view" }
        if modifiers == [.command, .shift] {
            if keyCode == kVK_ANSI_M || RemoteKeyboardShortcut.keyName(for: shortcut.keyCode) == "M" {
                return "for view-only mode"
            }
            if RemoteKeyboardShortcut.keyName(for: shortcut.keyCode) == "R" { return "for scanning devices" }
        }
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
}
