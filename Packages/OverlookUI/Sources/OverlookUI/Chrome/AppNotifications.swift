import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#endif

public extension Notification.Name {
    static let overlookOpenSettings = Notification.Name("overlook.openSettings")
}

#if os(macOS)
struct CleanViewKey: FocusedValueKey {
    typealias Value = Binding<Bool>
}

struct ViewOnlyModeKey: FocusedValueKey {
    typealias Value = Binding<Bool>
}

extension FocusedValues {
    /// The focused window's clean-view flag. Not published while that window is in full screen.
    var cleanView: Binding<Bool>? {
        get { self[CleanViewKey.self] }
        set { self[CleanViewKey.self] = newValue }
    }

    /// The view-only flag of the connection. Only published while the focused window is connected.
    var viewOnlyMode: Binding<Bool>? {
        get { self[ViewOnlyModeKey.self] }
        set { self[ViewOnlyModeKey.self] = newValue }
    }
}

public struct CleanViewCommands: Commands {
    @FocusedBinding(\.cleanView) private var isCleanView: Bool?

    public init() {}

    public var body: some Commands {
        CommandGroup(after: .toolbar) {
            Divider()
            // ⌃⌘C is also intercepted by InputManager while keyboard capture is active,
            // because the capture monitor consumes key events before menu key equivalents.
            Toggle("Clean View", isOn: Binding(
                get: { isCleanView ?? false },
                set: { isCleanView = $0 }
            ))
            .keyboardShortcut("c", modifiers: [.command, .control])
            .disabled(isCleanView == nil)
        }
    }
}

public struct InputModeCommands: Commands {
    @FocusedBinding(\.viewOnlyMode) private var isViewOnly: Bool?

    public init() {}

    public var body: some Commands {
        // Shares the section that CleanViewCommands opens with its divider.
        CommandGroup(after: .toolbar) {
            // ⌘⇧M is also intercepted by InputManager while keyboard capture is active,
            // because the capture monitor consumes key events before menu key equivalents.
            Toggle("View Only", isOn: Binding(
                get: { isViewOnly ?? false },
                set: { newValue in
                    // Holding ⌘⇧M must not flip the mode back and forth.
                    if let event = NSApp.currentEvent, event.type == .keyDown, event.isARepeat { return }
                    isViewOnly = newValue
                }
            ))
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .disabled(isViewOnly == nil)
        }
    }
}

public struct ShortcutBarCommands: Commands {
    public static let preferenceKey = "overlook.showsShortcutBar"
    @AppStorage(ShortcutBarCommands.preferenceKey) private var showsShortcutBar = true

    public init() {}

    public var body: some Commands {
        CommandGroup(after: .toolbar) {
            Toggle("Shortcut Bar", isOn: $showsShortcutBar)
        }
    }
}
#endif
