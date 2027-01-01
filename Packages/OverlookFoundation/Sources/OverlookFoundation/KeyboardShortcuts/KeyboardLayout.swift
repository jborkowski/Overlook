import Foundation

public enum KeyboardLayoutKind: Equatable, Hashable, Sendable {
    case qwertyUS
    case colemak
    case colemakPL
    case deviceKeymap(String)

    public init(identifier: String?) {
        let trimmed = identifier?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch trimmed.lowercased() {
        case "", "en-us":
            self = .qwertyUS
        case "colemak", "en-us-colemak":
            self = .colemak
        case "colemak-pl", "pl-colemak":
            self = .colemakPL
        default:
            self = .deviceKeymap(trimmed)
        }
    }

    public var identifier: String {
        switch self {
        case .qwertyUS: "en-us"
        case .colemak: "colemak"
        case .colemakPL: "colemak-pl"
        case .deviceKeymap(let keymap): keymap
        }
    }

    public var displayName: String {
        switch self {
        case .qwertyUS: "QWERTY (en-us)"
        case .colemak: "Colemak (EN)"
        case .colemakPL: "Colemak (PL)"
        case .deviceKeymap(let keymap): keymap
        }
    }
}

public enum LocalKeyboardLayout: String, CaseIterable, Identifiable, Sendable {
    case automatic
    case qwertyUS = "en-us"
    case colemak
    case colemakPL = "colemak-pl"

    public static let preferenceKey = "overlook.localKeyboardLayout"

    public var id: String { rawValue }

    public var displayName: String {
        self == .automatic ? "Automatic (System)" : KeyboardLayoutKind(identifier: rawValue).displayName
    }

    public static func selected(in defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .automatic
    }

    @MainActor
    public func resolvedLayout() -> KeyboardLayoutKind {
        self == .automatic ? KeyboardLayoutMapper.detectSystemLocalLayout() : KeyboardLayoutKind(identifier: rawValue)
    }
}
