import Foundation

public enum AppAppearance: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    public static let storageKey = "overlook.appAppearance"

    public var id: Self { self }

    public var displayName: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    public static func resolved(from rawValue: String) -> AppAppearance {
        AppAppearance(rawValue: rawValue) ?? .system
    }

    /// Maps the app appearance to GLKVM's `theme_mode` value (`"0"` Light, `"1"` Dark).
    public func glkvmThemeMode(systemIsDark: Bool) -> String {
        switch self {
        case .light: "0"
        case .dark: "1"
        case .system: systemIsDark ? "1" : "0"
        }
    }
}
