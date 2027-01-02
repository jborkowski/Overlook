import Foundation

public struct RemoteShortcutPreset: Identifiable, Equatable, Hashable, Sendable {
    public enum Category: String, CaseIterable, Hashable, Sendable {
        case quick
        case system
        case missingKey
        case navigation
        case function
        case device
    }

    public let id: String
    public let title: String
    public let shortTitle: String
    public let symbol: String?
    public let keys: [String]
    public let category: Category

    public init(
        id: String,
        title: String,
        shortTitle: String? = nil,
        symbol: String? = nil,
        keys: [String],
        category: Category
    ) {
        self.id = id
        self.title = title
        self.shortTitle = shortTitle ?? title
        self.symbol = symbol
        self.keys = keys
        self.category = category
    }
}

public enum ViewerShortcutCatalog: Sendable {
    // MARK: - Primary quick shortcuts

    public static let escape = RemoteShortcutPreset(
        id: "escape",
        title: "Escape",
        shortTitle: "Esc",
        symbol: "escape",
        keys: ["Escape"],
        category: .quick
    )

    public static let ctrlAltDelete = RemoteShortcutPreset(
        id: "ctrlAltDelete",
        title: "Ctrl+Alt+Delete",
        shortTitle: "Ctrl+Alt+Del",
        keys: ["ControlLeft", "AltLeft", "Delete"],
        category: .quick
    )

    public static let altTab = RemoteShortcutPreset(
        id: "altTab",
        title: "Alt+Tab",
        keys: ["AltLeft", "Tab"],
        category: .quick
    )

    public static let ctrlShiftEscape = RemoteShortcutPreset(
        id: "ctrlShiftEscape",
        title: "Ctrl+Shift+Esc",
        keys: ["ControlLeft", "ShiftLeft", "Escape"],
        category: .quick
    )

    public static let quickPresets: [RemoteShortcutPreset] = [
        escape,
        ctrlAltDelete,
        altTab,
        ctrlShiftEscape,
    ]

    // MARK: - System & windowing shortcuts

    public static let altF4 = RemoteShortcutPreset(
        id: "altF4",
        title: "Alt+F4",
        keys: ["AltLeft", "F4"],
        category: .system
    )

    public static let winKey = RemoteShortcutPreset(
        id: "winKey",
        title: "Win / Super",
        shortTitle: "Win",
        keys: ["MetaLeft"],
        category: .system
    )

    public static let winLock = RemoteShortcutPreset(
        id: "winLock",
        title: "Lock Screen (Win+L)",
        shortTitle: "Win+L",
        keys: ["MetaLeft", "KeyL"],
        category: .system
    )

    public static let winDisplay = RemoteShortcutPreset(
        id: "winDisplay",
        title: "Display Switch (Win+P)",
        shortTitle: "Win+P",
        keys: ["MetaLeft", "KeyP"],
        category: .system
    )

    public static let altShift = RemoteShortcutPreset(
        id: "altShift",
        title: "Switch Input (Alt+Shift)",
        shortTitle: "Alt+Shift",
        keys: ["AltLeft", "ShiftLeft"],
        category: .system
    )

    public static let ctrlAltBackspace = RemoteShortcutPreset(
        id: "ctrlAltBackspace",
        title: "Ctrl+Alt+Backspace",
        shortTitle: "Ctrl+Alt+⌫",
        keys: ["ControlLeft", "AltLeft", "Backspace"],
        category: .system
    )

    public static let systemPresets: [RemoteShortcutPreset] = [
        altF4,
        winKey,
        winLock,
        winDisplay,
        altShift,
        ctrlAltBackspace,
    ]

    // MARK: - Keys missing on Apple keyboards

    public static let insert = RemoteShortcutPreset(
        id: "insert",
        title: "Insert",
        keys: ["Insert"],
        category: .missingKey
    )

    public static let printScreen = RemoteShortcutPreset(
        id: "printScreen",
        title: "Print Screen",
        shortTitle: "PrtSc",
        keys: ["PrintScreen"],
        category: .missingKey
    )

    public static let forwardDelete = RemoteShortcutPreset(
        id: "forwardDelete",
        title: "Forward Delete",
        shortTitle: "Del",
        keys: ["Delete"],
        category: .missingKey
    )

    public static let scrollLock = RemoteShortcutPreset(
        id: "scrollLock",
        title: "Scroll Lock",
        shortTitle: "ScrLk",
        keys: ["ScrollLock"],
        category: .missingKey
    )

    public static let pauseBreak = RemoteShortcutPreset(
        id: "pauseBreak",
        title: "Pause / Break",
        shortTitle: "Pause",
        keys: ["Pause"],
        category: .missingKey
    )

    public static let contextMenu = RemoteShortcutPreset(
        id: "contextMenu",
        title: "Context Menu",
        shortTitle: "Menu",
        keys: ["ContextMenu"],
        category: .missingKey
    )

    public static let missingKeyPresets: [RemoteShortcutPreset] = [
        insert,
        printScreen,
        forwardDelete,
        scrollLock,
        pauseBreak,
        contextMenu,
    ]

    // MARK: - Navigation keys

    public static let home = RemoteShortcutPreset(
        id: "home",
        title: "Home",
        keys: ["Home"],
        category: .navigation
    )

    public static let end = RemoteShortcutPreset(
        id: "end",
        title: "End",
        keys: ["End"],
        category: .navigation
    )

    public static let pageUp = RemoteShortcutPreset(
        id: "pageUp",
        title: "Page Up",
        shortTitle: "PgUp",
        keys: ["PageUp"],
        category: .navigation
    )

    public static let pageDown = RemoteShortcutPreset(
        id: "pageDown",
        title: "Page Down",
        shortTitle: "PgDn",
        keys: ["PageDown"],
        category: .navigation
    )

    public static let navigationPresets: [RemoteShortcutPreset] = [
        home,
        end,
        pageUp,
        pageDown,
    ]

    // MARK: - Function keys

    public static let functionPresets: [RemoteShortcutPreset] = (1...12).map { index in
        RemoteShortcutPreset(
            id: "f\(index)",
            title: "F\(index)",
            keys: ["F\(index)"],
            category: .function
        )
    }

    public static let allBuiltInPresets: [RemoteShortcutPreset] =
        quickPresets + systemPresets + missingKeyPresets + navigationPresets + functionPresets

    public static func uniqueDeviceShortcuts(
        from descriptors: [(label: String, keys: [String])]
    ) -> [RemoteShortcutPreset] {
        var seenKeySequences = Set(allBuiltInPresets.map(\.keys))
        var result: [RemoteShortcutPreset] = []
        for descriptor in descriptors {
            let sanitizedKeys = descriptor.keys
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            guard !sanitizedKeys.isEmpty else { continue }
            guard seenKeySequences.insert(sanitizedKeys).inserted else { continue }
            let trimmedLabel = descriptor.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = trimmedLabel.isEmpty ? sanitizedKeys.joined(separator: " + ") : trimmedLabel
            result.append(
                RemoteShortcutPreset(
                    id: "device.\(sanitizedKeys.joined(separator: "+"))",
                    title: title,
                    shortTitle: title,
                    symbol: nil,
                    keys: sanitizedKeys,
                    category: .device
                )
            )
        }
        return result
    }
}
