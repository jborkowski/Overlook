import Foundation
import OverlookFoundation
import Testing

struct RemoteShortcutPresetTests {
    @Test func atxStateIsBoardAvailable() throws {
        let disabled = ATXState(enabled: false, busy: false, poweredOn: true)
        #expect(!disabled.isBoardAvailable)
        #expect(disabled.poweredOn == nil)

        let disabledBusy = ATXState(enabled: false, busy: true)
        #expect(!disabledBusy.isBoardAvailable)

        let enabledIdle = ATXState(enabled: true, busy: false, poweredOn: false)
        #expect(enabledIdle.isBoardAvailable)

        let enabledBusy = ATXState(enabled: true, busy: true, poweredOn: true)
        #expect(enabledBusy.isBoardAvailable)

        let decodedUnavailable = try JSONDecoder().decode(
            ATXState.self,
            from: Data(#"{"enabled":false,"busy":false,"power":"on"}"#.utf8)
        )
        #expect(!decodedUnavailable.isBoardAvailable)

        let decodedAvailable = try JSONDecoder().decode(
            ATXState.self,
            from: Data(#"{"enabled":true,"busy":false,"power":"off"}"#.utf8)
        )
        #expect(decodedAvailable.isBoardAvailable)

        let absent: ATXState? = nil
        #expect((absent?.isBoardAvailable == true) == false)
    }

    @Test func catalogBuiltInPresetsAreUniqueAndValid() {
        let all = ViewerShortcutCatalog.allBuiltInPresets
        #expect(!all.isEmpty)
        #expect(Set(all.map(\.id)).count == all.count)
        #expect(Set(all.map(\.keys)).count == all.count)

        for preset in all {
            #expect(!preset.id.isEmpty)
            #expect(!preset.title.isEmpty)
            #expect(!preset.shortTitle.isEmpty)
            #expect(!preset.keys.isEmpty)
            #expect(preset.keys.allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        }

        #expect(ViewerShortcutCatalog.quickPresets.map(\.keys) == [
            ["Escape"],
            ["ControlLeft", "AltLeft", "Delete"],
            ["AltLeft", "Tab"],
            ["ControlLeft", "ShiftLeft", "Escape"],
        ])
        #expect(ViewerShortcutCatalog.systemPresets.map(\.id) == [
            "altF4", "winKey", "winLock", "winDisplay", "altShift", "ctrlAltBackspace",
        ])
        #expect(ViewerShortcutCatalog.missingKeyPresets.map(\.keys) == [
            ["Insert"],
            ["PrintScreen"],
            ["Delete"],
            ["ScrollLock"],
            ["Pause"],
            ["ContextMenu"],
        ])
        #expect(ViewerShortcutCatalog.navigationPresets.map(\.keys) == [
            ["Home"], ["End"], ["PageUp"], ["PageDown"],
        ])
        #expect(ViewerShortcutCatalog.functionPresets.count == 12)
        #expect(ViewerShortcutCatalog.functionPresets.first?.keys == ["F1"])
        #expect(ViewerShortcutCatalog.functionPresets.last?.keys == ["F12"])
    }

    @Test func uniqueDeviceShortcutsSanitizesAndDeduplicates() {
        let descriptors: [(label: String, keys: [String])] = [
            // Empty / whitespace-only keys are skipped
            (label: "Empty", keys: []),
            (label: "Whitespace", keys: ["", "   ", "\n"]),
            // Built-in duplicate (even with whitespace) is skipped
            (label: "Reboot", keys: [" ControlLeft ", "AltLeft", "Delete"]),
            (label: "F10 alias", keys: ["F10"]),
            // Valid custom shortcut with whitespace in label and keys
            (label: "  Run Dialog  ", keys: [" MetaLeft ", "", " KeyR "]),
            // Duplicate of the earlier custom shortcut is skipped
            (label: "Duplicate Run", keys: ["MetaLeft", "KeyR"]),
            // Empty label falls back to joined sanitized keys
            (label: "   ", keys: ["ControlLeft", "AltLeft", "F1"]),
        ]

        let result = ViewerShortcutCatalog.uniqueDeviceShortcuts(from: descriptors)
        #expect(result.count == 2)

        #expect(result[0].title == "Run Dialog")
        #expect(result[0].shortTitle == "Run Dialog")
        #expect(result[0].keys == ["MetaLeft", "KeyR"])
        #expect(result[0].category == .device)

        #expect(result[1].title == "ControlLeft + AltLeft + F1")
        #expect(result[1].shortTitle == "ControlLeft + AltLeft + F1")
        #expect(result[1].keys == ["ControlLeft", "AltLeft", "F1"])
        #expect(result[1].category == .device)
    }
}
