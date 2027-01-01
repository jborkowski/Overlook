import Foundation
#if os(macOS)
import AppKit
import Carbon

public typealias KeyboardModifierFlags = NSEvent.ModifierFlags
#elseif os(iOS) || os(visionOS)
import UIKit

public typealias KeyboardModifierFlags = UIKeyModifierFlags

public extension KeyboardModifierFlags {
    static var option: Self { .alternate }
}
#endif

/// Actions that send keys to the remote computer from a local shortcut while keyboard
/// capture is active, for keys a Mac keyboard cannot produce or that macOS intercepts.
public enum RemoteKeyboardAction: String, CaseIterable, Identifiable, Sendable {
    case insert
    case ctrlAltDelete
    case paste
    case copyScreenText

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .insert: return "Insert"
        case .ctrlAltDelete: return "Ctrl+Alt+Delete"
        #if os(macOS)
        case .paste: return "Type Mac Clipboard on Remote"
        case .copyScreenText: return "Copy Screen Text to Mac…"
        #elseif os(visionOS)
        case .paste: return "Type Vision Pro Clipboard on Remote"
        case .copyScreenText: return "Copy Screen Text to Vision Pro…"
        #elseif os(iOS)
        case .paste: return "Type iPad Clipboard on Remote"
        case .copyScreenText: return "Copy Screen Text to iPad…"
        #endif
        }
    }

    /// Only paste is enabled by default. Insert and Ctrl+Alt+Delete have no default, so no
    /// combination that already reaches the remote (such as ⌘= for zoom) is taken away.
    public var defaultShortcut: RemoteKeyboardShortcut? {
        switch self {
        case .insert, .ctrlAltDelete, .copyScreenText:
            return nil
        case .paste:
            #if os(macOS)
            return RemoteKeyboardShortcut(keyCode: UInt16(kVK_ANSI_V), modifiers: [.command, .shift])
            #elseif os(iOS) || os(visionOS)
            return KeyboardHID.keyCode(for: .keyboardV).map {
                RemoteKeyboardShortcut(keyCode: $0, modifiers: [.command, .shift])
            }
            #endif
        }
    }

    public var isClipboardAction: Bool { self == .paste || self == .copyScreenText }

    /// HID key names pressed in this order and released in reverse. Empty for paste, which
    /// types the clipboard through the device's text API instead.
    public var remoteKeys: [String] {
        switch self {
        case .insert: return ["Insert"]
        case .ctrlAltDelete: return ["ControlLeft", "AltLeft", "Delete"]
        case .paste, .copyScreenText: return []
        }
    }
}

/// A local shortcut: a physical key (layout independent) plus the exact modifiers.
public struct RemoteKeyboardShortcut: Codable, Hashable, Sendable {
    public static let relevantModifiers: KeyboardModifierFlags = [.control, .option, .shift, .command]

    public let keyCode: UInt16
    private let modifierFlags: UInt

    public init(keyCode: UInt16, modifiers: KeyboardModifierFlags) {
        self.keyCode = keyCode
        self.modifierFlags = UInt(modifiers.intersection(Self.relevantModifiers).rawValue)
    }

    public var modifiers: KeyboardModifierFlags {
        #if os(macOS)
        KeyboardModifierFlags(rawValue: modifierFlags).intersection(Self.relevantModifiers)
        #elseif os(iOS) || os(visionOS)
        KeyboardModifierFlags(rawValue: Int(bitPattern: modifierFlags)).intersection(Self.relevantModifiers)
        #endif
    }

    public func matches(keyCode: UInt16, modifiers: KeyboardModifierFlags) -> Bool {
        self.keyCode == keyCode && self.modifiers == modifiers.intersection(Self.relevantModifiers)
    }

    public var displayString: String {
        var result = ""
        if modifiers.contains(.control) { result += "⌃" }
        if modifiers.contains(.option) { result += "⌥" }
        if modifiers.contains(.shift) { result += "⇧" }
        if modifiers.contains(.command) { result += "⌘" }
        return result + Self.keyName(for: keyCode)
    }

    public static func isModifierKey(_ keyCode: UInt16) -> Bool {
        if KeyboardHID.modifier(forKeyCode: keyCode) != nil || KeyboardHID.hidName(forKeyCode: keyCode) == "CapsLock" { return true }
        #if os(macOS)
        return keyCode == UInt16(kVK_Function)
        #else
        return false
        #endif
    }

    #if os(iOS) || os(visionOS)
    @MainActor
    public init?(key: UIKey) {
        guard let code = KeyboardHID.keyCode(for: key.keyCode), !Self.isModifierKey(code) else { return nil }
        self.init(keyCode: code, modifiers: key.modifierFlags)
    }
    #endif

    /// The key's label on the current keyboard layout, e.g. `´` or `=` for the same key.
    public static func keyName(for keyCode: UInt16) -> String {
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
        #elseif os(iOS) || os(visionOS)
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
public struct RemoteKeyboardShortcuts: Equatable, Sendable {
    private static let globalKey = "overlook.remoteKeyboardShortcuts"
    private static let connectionPrefix = "overlook.clipboard.connection.v1."
    private typealias Stored = [String: RemoteKeyboardShortcut?]
    private var overrides: [RemoteKeyboardAction: RemoteKeyboardShortcut?] = [:]

    public init() {}

    public static func connectionKey(_ address: String) -> String { connectionPrefix + address.lowercased() }

    public subscript(action: RemoteKeyboardAction) -> RemoteKeyboardShortcut? {
        if let override = overrides[action] { return override }
        return action.defaultShortcut
    }

    public func action(forKeyCode keyCode: UInt16, modifiers: KeyboardModifierFlags) -> RemoteKeyboardAction? {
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

    public func validationError(for shortcut: RemoteKeyboardShortcut, action: RemoteKeyboardAction) -> String? {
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
        #elseif os(iOS) || os(visionOS)
        if key == "Escape" { return "for Escape" }
        #endif
        return nil
    }

    private static func stored(_ key: String, in defaults: UserDefaults) -> Stored {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode(Stored.self, from: data)) ?? [:]
    }

    public static func load(for connection: String? = nil, from defaults: UserDefaults = .standard) -> Self {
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

    public static func save(_ shortcut: RemoteKeyboardShortcut?, for action: RemoteKeyboardAction, connection: String?,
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
