import Foundation
import SwiftUI
import Testing
#if os(macOS)
import AppKit
import ApplicationServices
#elseif os(iOS) || os(visionOS)
import UIKit
#endif
@testable import OverlookUI
@testable import OverlookDevice
@testable import OverlookFoundation
@testable import OverlookInput
@testable import OverlookStreaming

@Suite(.serialized)
@MainActor
struct ControlBarAndShortcutBarTests {
    private final class StubInputTransport: InputTransport {
        var isConnected = true
        var isConnecting = false
        var isStreamStalled = false
        var events: [InputEvent] = []

        func sendInputEvent(_ event: InputEvent) {
            events.append(event)
        }
    }

    // MARK: - ContentControlBar cluster & power visibility helpers

    #if os(macOS)
    @Test func macOSWideClustersConsolidateIntoThreeGroupsAndRespectPowerAndFullscreen() {
        let withPower = ContentControlBar.macOSWideClusters(fullscreen: false, showsPowerControls: true)
        #expect(withPower == [
            [.devices],
            [.fit, .clean, .typeClipboard, .viewOnly],
            [.audio, .media, .power, .settings],
        ])

        let withoutPower = ContentControlBar.macOSWideClusters(fullscreen: false, showsPowerControls: false)
        #expect(withoutPower == [
            [.devices],
            [.fit, .clean, .typeClipboard, .viewOnly],
            [.audio, .media, .settings],
        ])
        #expect(!withoutPower.flatMap { $0 }.contains(.power))

        let fullscreenWithoutPower = ContentControlBar.macOSWideClusters(fullscreen: true, showsPowerControls: false)
        #expect(fullscreenWithoutPower == [
            [.devices],
            [.fit, .typeClipboard, .viewOnly],
            [.audio, .media, .settings],
        ])
    }
    #endif

    @Test func compactAndMobileActionListsOmitPowerWhenUnavailable() {
        #if os(macOS)
        let compactNoPower = ContentControlBar.macOSCompactMenuActions(fullscreen: false, showsPowerControls: false)
        #expect(!compactNoPower.contains(.power))
        #expect(compactNoPower.contains(.media))
        #expect(compactNoPower.contains(.settings))

        let compactWithPower = ContentControlBar.macOSCompactMenuActions(fullscreen: false, showsPowerControls: true)
        #expect(compactWithPower.contains(.power))

        let compactFullscreen = ContentControlBar.macOSCompactMenuActions(fullscreen: true, showsPowerControls: false)
        #expect(!compactFullscreen.contains(.clean))
        #expect(!compactFullscreen.contains(.power))
        #endif

        let mobileTrailingHidden = ContentControlBar.mobileWideTrailingActions(connected: true, showsPowerControls: false)
        #expect(mobileTrailingHidden == [.media, .clean, .settings])

        let mobileTrailingShown = ContentControlBar.mobileWideTrailingActions(connected: true, showsPowerControls: true)
        #expect(mobileTrailingShown == [.media, .power, .clean, .settings])

        let overflowHidden = ContentControlBar.mobileCompactOverflowActions(showsPowerControls: false)
        #expect(overflowHidden == [.media, .clean, .settings])

        let overflowShown = ContentControlBar.mobileCompactOverflowActions(showsPowerControls: true)
        #expect(overflowShown == [.media, .power, .clean, .settings])
    }

    // MARK: - ViewerShortcutBar visibility & layout helpers

    @Test func shortcutBarVisibilityRulesAndReleaseEscapeHatch() {
        #expect(ViewerShortcutBarVisibility.showsBar(
            isConnected: true,
            isCleanView: false,
            isOCRModeEnabled: false,
            showsRecoveryOverlay: false,
            isStreamPausedForBackground: false,
            showsShortcutBar: true
        ))

        let hiddenCases: [(Bool, Bool, Bool, Bool, Bool, Bool)] = [
            (false, false, false, false, false, true),
            (true, true, false, false, false, true),
            (true, false, true, false, false, true),
            (true, false, false, true, false, true),
            (true, false, false, false, true, true),
            (true, false, false, false, false, false),
        ]
        for (connected, clean, ocr, recovery, paused, pref) in hiddenCases {
            #expect(!ViewerShortcutBarVisibility.showsBar(
                isConnected: connected,
                isCleanView: clean,
                isOCRModeEnabled: ocr,
                showsRecoveryOverlay: recovery,
                isStreamPausedForBackground: paused,
                showsShortcutBar: pref
            ))
        }

        // Escape hatch only appears when shortcut bar is toggled off AND exclusive capture is held.
        #expect(ViewerShortcutBarVisibility.showsReleaseEscapeHatch(
            isConnected: true,
            isOCRModeEnabled: false,
            showsRecoveryOverlay: false,
            isStreamPausedForBackground: false,
            showsShortcutBar: false,
            isViewOnly: false,
            usesExclusiveKeyboard: true,
            hasExclusiveControl: true
        ))
        #expect(!ViewerShortcutBarVisibility.showsReleaseEscapeHatch(
            isConnected: true,
            isOCRModeEnabled: false,
            showsRecoveryOverlay: false,
            isStreamPausedForBackground: false,
            showsShortcutBar: true,
            isViewOnly: false,
            usesExclusiveKeyboard: true,
            hasExclusiveControl: true
        ))
        #expect(!ViewerShortcutBarVisibility.showsReleaseEscapeHatch(
            isConnected: true,
            isOCRModeEnabled: false,
            showsRecoveryOverlay: false,
            isStreamPausedForBackground: false,
            showsShortcutBar: false,
            isViewOnly: true,
            usesExclusiveKeyboard: true,
            hasExclusiveControl: true
        ))
        #expect(!ViewerShortcutBarVisibility.showsReleaseEscapeHatch(
            isConnected: true,
            isOCRModeEnabled: false,
            showsRecoveryOverlay: false,
            isStreamPausedForBackground: false,
            showsShortcutBar: false,
            isViewOnly: false,
            usesExclusiveKeyboard: true,
            hasExclusiveControl: false
        ))
        #expect(!ViewerShortcutBarVisibility.showsReleaseEscapeHatch(
            isConnected: true,
            isOCRModeEnabled: true,
            showsRecoveryOverlay: false,
            isStreamPausedForBackground: false,
            showsShortcutBar: false,
            isViewOnly: false,
            usesExclusiveKeyboard: true,
            hasExclusiveControl: true
        ))
    }

    @Test func shortcutBarNarrowWidthAdaptationAndDeviceShortcutCatalog() {
        let wideInline = ViewerShortcutBarLayout.inlineQuickPresets(availableWidth: 560)
        #expect(wideInline.map(\.shortTitle) == ["Esc", "Ctrl+Alt+Del", "Alt+Tab", "Ctrl+Shift+Esc"])
        #expect(ViewerShortcutBarLayout.menuQuickPresets(availableWidth: 560).isEmpty)

        let narrowInline = ViewerShortcutBarLayout.inlineQuickPresets(availableWidth: 559)
        #expect(narrowInline.map(\.shortTitle) == ["Esc", "Ctrl+Alt+Del"])
        #expect(ViewerShortcutBarLayout.menuQuickPresets(availableWidth: 559).map(\.shortTitle) == ["Alt+Tab", "Ctrl+Shift+Esc"])

        let adapted = ViewerShortcutBarLayout.deviceShortcutPresets(from: [
            GLKVMSystemConfigShortcut(keys: ["ControlLeft", "AltLeft", "Delete"], label: "Duplicate CAD"),
            GLKVMSystemConfigShortcut(keys: ["ControlLeft", "AltLeft", "KeyT"], label: "Terminal"),
            GLKVMSystemConfigShortcut(keys: ["MetaLeft", "KeyR"], label: ""),
        ])
        #expect(adapted.map(\.title) == ["Terminal", "MetaLeft + KeyR"])
        #expect(adapted.map(\.keys) == [["ControlLeft", "AltLeft", "KeyT"], ["MetaLeft", "KeyR"]])
    }

    // MARK: - macOS NSHostingView / NSAccessibility rendering checks

    #if os(macOS)
    @Test func contentControlBarHidesPowerControlsAcrossAllLayoutsWhenUnavailable() async {
        let layouts: [ContentControlBar.Layout] = [.labeled, .compact, .icons, .menu, .minimal]

        for layout in layouts {
            let hiddenSnapshot = await inspectHostedView(
                makeControlBar(layout: layout, showsPowerControls: false)
                    .environment(KVMDeviceManager())
            )
            #expect(!hiddenSnapshot.allStrings.contains(where: { $0.localizedCaseInsensitiveContains("Power") }))
            if layout == .menu || layout == .minimal {
                #expect(hiddenSnapshot.allStrings.contains("Viewer controls"))
            } else {
                #expect(hiddenSnapshot.allStrings.contains("Virtual Media"))
                #expect(hiddenSnapshot.allStrings.contains("Settings"))
            }
        }

        for layout in [ContentControlBar.Layout.labeled, .compact, .icons] {
            let shownSnapshot = await inspectHostedView(
                makeControlBar(layout: layout, showsPowerControls: true)
                    .environment(KVMDeviceManager())
            )
            #expect(shownSnapshot.allStrings.contains("Power Controls"))
        }
    }

    @Test func viewerShortcutBarRendersQuickShortcutsNarrowAdaptationAndReleasePill() async {
        let transport = StubInputTransport()
        let input = InputManager()
        input.setTransportMode(.webRTC)
        input.setup(with: transport)
        let powerProfile = PowerProfile()

        let wideSnapshot = await inspectHostedView(
            ViewerShortcutBar(availableWidth: 800, isViewOnly: false)
                .environment(input)
                .environment(powerProfile)
        )
        #expect(wideSnapshot.allStrings.contains("Escape"))
        #expect(wideSnapshot.allStrings.contains("Ctrl+Alt+Delete"))
        #expect(wideSnapshot.allStrings.contains("Alt+Tab"))
        #expect(wideSnapshot.allStrings.contains("Ctrl+Shift+Esc"))
        #expect(wideSnapshot.allStrings.contains("Keys"))
        #expect(wideSnapshot.allStrings.contains("Collapse shortcut bar"))

        let narrowSnapshot = await inspectHostedView(
            ViewerShortcutBar(availableWidth: 460, isViewOnly: false)
                .environment(input)
                .environment(powerProfile)
        )
        #expect(narrowSnapshot.allStrings.contains("Escape"))
        #expect(narrowSnapshot.allStrings.contains("Ctrl+Alt+Delete"))
        #expect(!narrowSnapshot.allStrings.contains("Alt+Tab"))
        #expect(!narrowSnapshot.allStrings.contains("Ctrl+Shift+Esc"))

        let collapsedSnapshot = await inspectHostedView(
            ViewerShortcutBar(availableWidth: 800, isViewOnly: false, initiallyCollapsed: true)
                .environment(input)
                .environment(powerProfile)
        )
        #expect(collapsedSnapshot.allStrings.contains("Expand shortcut bar"))
        #expect(!collapsedSnapshot.allStrings.contains("Ctrl+Alt+Delete"))

        let pillSnapshot = await inspectHostedView(
            ViewerShortcutReleasePill()
                .environment(input)
                .environment(powerProfile)
        )
        #expect(pillSnapshot.allStrings.contains(where: { $0.hasPrefix("Release control with") }))
    }

    @Test func viewerShortcutBarGatingAndPressDispatchThroughInputManager() async {
        let transport = StubInputTransport()
        let input = InputManager()
        input.setTransportMode(.webRTC)
        input.setup(with: transport)
        let powerProfile = PowerProfile()

        // Enabled state: pressing Escape button sends Escape key down + up.
        let enabledResult = await inspectAndPressButton(
            titled: "Escape",
            in: ViewerShortcutBar(availableWidth: 800, isViewOnly: false)
                .environment(input)
                .environment(powerProfile)
        )
        #expect(enabledResult.found)
        #expect(enabledResult.enabled)
        #expect(transport.events.count == 2)
        #expect(transport.events.map { $0.data["isKeyDown"] } == [.bool(true), .bool(false)])

        // View-only state: buttons are disabled and cannot dispatch shortcuts.
        transport.events.removeAll()
        input.setViewOnly(true)
        let viewOnlyResult = await inspectAndPressButton(
            titled: "Escape",
            in: ViewerShortcutBar(availableWidth: 800, isViewOnly: true)
                .environment(input)
                .environment(powerProfile)
        )
        #expect(viewOnlyResult.found)
        #expect(!viewOnlyResult.enabled)
        #expect(transport.events.isEmpty)
    }

    private func makeControlBar(
        layout: ContentControlBar.Layout,
        showsPowerControls: Bool
    ) -> ContentControlBar {
        ContentControlBar(
            layout: layout,
            fullscreen: false,
            connected: true,
            connecting: false,
            reconnecting: false,
            showingConnections: .constant(false),
            showingAudio: .constant(false),
            canFit: true,
            selectingText: false,
            viewOnly: false,
            canTypeClipboard: true,
            canTypeRemotePassword: false,
            canCopyScreenText: true,
            shortcuts: RemoteKeyboardShortcuts(),
            microphoneOn: false,
            canOpenDeviceTools: true,
            showsPowerControls: showsPowerControls,
            connectionsPopoverContent: { EmptyView() },
            audioPopoverContent: { EmptyView() },
            perform: { _ in }
        )
    }

    private struct HostedViewSnapshot {
        let allStrings: [String]
    }

    @MainActor
    private final class TestAppDelegate: NSObject, NSApplicationDelegate {
        func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
            false
        }
    }

    @MainActor
    private static let testAppDelegate = TestAppDelegate()

    @MainActor
    private static let sharedHostWindow: NSWindow = {
        ProcessInfo.processInfo.disableAutomaticTermination("OverlookUITests")
        ProcessInfo.processInfo.disableSuddenTermination()
        let app = NSApplication.shared
        if app.delegate == nil {
            app.delegate = testAppDelegate
        }
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 1280, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }()

    private func pumpMainRunLoop(seconds: TimeInterval = 0.01) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func withHostedWindow<V: View, R>(
        width: CGFloat,
        view: V,
        perform body: (String, NSHostingView<V>) async -> R
    ) async -> R {
        let windowTitle = "OverlookUITest-\(UUID().uuidString)"
        let window = Self.sharedHostWindow
        window.setContentSize(NSSize(width: width, height: 120))
        window.title = windowTitle
        let hosting = NSHostingView(rootView: view)
        window.contentView = hosting
        window.orderBack(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }

        for _ in 0..<4 {
            hosting.layoutSubtreeIfNeeded()
            pumpMainRunLoop(seconds: 0.01)
            try? await Task.sleep(for: .milliseconds(10))
        }

        return await body(windowTitle, hosting)
    }

    private func inspectHostedView<V: View>(_ view: V) async -> HostedViewSnapshot {
        await withHostedWindow(width: 1280, view: view) { windowTitle, _ in
            HostedViewSnapshot(allStrings: collectAXStrings(inWindowTitled: windowTitle))
        }
    }

    private func inspectAndPressButton<V: View>(
        titled targetLabel: String,
        in view: V
    ) async -> (found: Bool, enabled: Bool) {
        await withHostedWindow(width: 960, view: view) { windowTitle, hosting in
            guard let target = findAXButton(labeled: targetLabel, inWindowTitled: windowTitle) else {
                return (false, false)
            }
            let isEnabled = (axAttribute(target, kAXEnabledAttribute as CFString) as? Bool) ?? false
            if isEnabled {
                _ = pressInProcessAccessibilityButton(labeled: targetLabel, in: hosting)
                pumpMainRunLoop(seconds: 0.02)
            }
            return (true, isEnabled)
        }
    }

    @discardableResult
    private func pressInProcessAccessibilityButton(labeled target: String, in root: Any) -> Bool {
        let labelSelector = NSSelectorFromString("accessibilityLabel")
        let titleSelector = NSSelectorFromString("accessibilityTitle")
        let roleSelector = NSSelectorFromString("accessibilityRole")
        let childrenSelector = NSSelectorFromString("accessibilityChildren")
        let pressSelector = NSSelectorFromString("accessibilityPerformPress")
        var visited = Set<ObjectIdentifier>()

        func walk(_ element: Any) -> Bool {
            let obj = element as AnyObject
            guard visited.insert(ObjectIdentifier(obj)).inserted else { return false }
            let role = obj.responds(to: roleSelector)
                ? obj.perform(roleSelector)?.takeUnretainedValue() as? NSAccessibility.Role
                : nil
            let label = obj.responds(to: labelSelector)
                ? obj.perform(labelSelector)?.takeUnretainedValue() as? String
                : nil
            let title = obj.responds(to: titleSelector)
                ? obj.perform(titleSelector)?.takeUnretainedValue() as? String
                : nil
            if role == .button, (label == target || title == target), obj.responds(to: pressSelector) {
                _ = obj.perform(pressSelector)
                return true
            }
            if obj.responds(to: childrenSelector),
               let children = obj.perform(childrenSelector)?.takeUnretainedValue() as? [Any] {
                for child in children where walk(child) {
                    return true
                }
            }
            if let view = element as? NSView {
                for subview in view.subviews where walk(subview) {
                    return true
                }
            }
            return false
        }

        return walk(root)
    }

    private func axAttribute(_ element: AXUIElement, _ name: CFString) -> AnyObject? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name, &value) == .success else { return nil }
        return value
    }

    private func findAXWindow(titled windowTitle: String) -> AXUIElement? {
        let axApp = AXUIElementCreateApplication(getpid())
        let candidates = (axAttribute(axApp, kAXWindowsAttribute as CFString) as? [AXUIElement])
            ?? (axAttribute(axApp, kAXChildrenAttribute as CFString) as? [AXUIElement])
            ?? []
        return candidates.first { element in
            (axAttribute(element, kAXTitleAttribute as CFString) as? String) == windowTitle
        }
    }

    private func findAXButton(labeled target: String, inWindowTitled windowTitle: String) -> AXUIElement? {
        guard let windowElement = findAXWindow(titled: windowTitle) else { return nil }

        func walk(_ element: AXUIElement) -> AXUIElement? {
            let role = axAttribute(element, kAXRoleAttribute as CFString) as? String
            let title = axAttribute(element, kAXTitleAttribute as CFString) as? String
            let desc = axAttribute(element, kAXDescriptionAttribute as CFString) as? String
            if role == (kAXButtonRole as String), (title == target || desc == target) {
                return element
            }
            if let children = axAttribute(element, kAXChildrenAttribute as CFString) as? [AXUIElement] {
                for child in children {
                    if let match = walk(child) { return match }
                }
            }
            return nil
        }

        return walk(windowElement)
    }

    private func collectAXStrings(inWindowTitled windowTitle: String) -> [String] {
        guard let windowElement = findAXWindow(titled: windowTitle) else { return [] }
        var result: [String] = []

        func walk(_ element: AXUIElement, isRoot: Bool) {
            if !isRoot {
                if let title = axAttribute(element, kAXTitleAttribute as CFString) as? String, !title.isEmpty {
                    result.append(title)
                }
                if let desc = axAttribute(element, kAXDescriptionAttribute as CFString) as? String, !desc.isEmpty {
                    result.append(desc)
                }
                if let value = axAttribute(element, kAXValueAttribute as CFString) as? String, !value.isEmpty {
                    result.append(value)
                }
            }
            if let children = axAttribute(element, kAXChildrenAttribute as CFString) as? [AXUIElement] {
                for child in children {
                    walk(child, isRoot: false)
                }
            }
        }

        walk(windowElement, isRoot: true)
        return result
    }
    #elseif os(iOS)
    @Test func iOSAccessoryKeyboardBarIsGroupedAndDispatchesModifiersAndSpecialKeys() {
        let session = PadInputTestSession()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        window.addSubview(session.container)
        window.makeKeyAndVisible()
        session.configure(showsKeyboard: true)

        let accessory = session.container.subviews.compactMap(\.inputAccessoryView).first
        #expect(accessory != nil)

        func collectButtons(in view: UIView) -> [UIButton] {
            var buttons: [UIButton] = []
            if let button = view as? UIButton { buttons.append(button) }
            for subview in view.subviews {
                buttons.append(contentsOf: collectButtons(in: subview))
            }
            return buttons
        }

        let buttons = accessory.map(collectButtons(in:)) ?? []
        #expect(buttons.map { $0.configuration?.title ?? "" } == [
            "Hide", "Ctrl", "Alt", "Cmd", "Shift",
            "Esc", "Tab", "←", "↑", "↓", "→",
            "Ctrl+Alt+Del", "Keys", "F1–F12", "Shortcuts",
        ])
        #expect(buttons.first?.accessibilityLabel == "Hide Remote Keyboard")
        #expect(buttons.first(where: { $0.configuration?.title == "Ctrl+Alt+Del" })?.accessibilityLabel == "Control Alt Delete")
        #expect(buttons.first(where: { $0.configuration?.title == "Keys" })?.menu != nil)
        #expect(buttons.first(where: { $0.configuration?.title == "F1–F12" })?.menu != nil)
        #expect(buttons.first(where: { $0.configuration?.title == "Shortcuts" })?.menu != nil)

        // Sticky modifier toggles selection + accessibility trait and clears after sending Esc.
        let ctrl = buttons.first { $0.configuration?.title == "Ctrl" }
        #expect(ctrl != nil)
        ctrl?.sendActions(for: .touchUpInside)
        #expect(ctrl?.isSelected == true)
        #expect(ctrl?.accessibilityTraits.contains(.selected) == true)

        let esc = buttons.first { $0.configuration?.title == "Esc" }
        esc?.sendActions(for: .touchUpInside)
        #expect(ctrl?.isSelected == false)
    }
    #endif
}
