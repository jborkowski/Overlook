import Foundation

public enum KeyboardLayoutKind: Equatable, Hashable, Sendable {
    case qwertyUS
    case colemak
    case deviceKeymap(String)

    public init(identifier: String?) {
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

    public var identifier: String {
        switch self {
        case .qwertyUS: "en-us"
        case .colemak: "colemak"
        case .deviceKeymap(let keymap): keymap
        }
    }

    public var displayName: String {
        switch self {
        case .qwertyUS: "QWERTY (en-us)"
        case .colemak: "Colemak (US)"
        case .deviceKeymap(let keymap): keymap
        }
    }
}

public enum LocalKeyboardLayout: String, CaseIterable, Identifiable, Sendable {
    case automatic
    case qwertyUS = "en-us"
    case colemak

    public static let preferenceKey = "overlook.localKeyboardLayout"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .automatic: "Automatic (System)"
        case .qwertyUS: KeyboardLayoutKind.qwertyUS.displayName
        case .colemak: KeyboardLayoutKind.colemak.displayName
        }
    }

    public static func selected(in defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .automatic
    }

    @MainActor
    public func resolvedLayout() -> KeyboardLayoutKind {
        switch self {
        case .automatic: KeyboardLayoutMapper.detectSystemLocalLayout()
        case .qwertyUS: .qwertyUS
        case .colemak: .colemak
        }
    }
}
