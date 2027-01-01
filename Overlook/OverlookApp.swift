import AppIntents
import SwiftUI
#if canImport(WebRTC)
import WebRTC
#endif
import Vision
import Network

@main
struct OverlookApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #else
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    #endif
    
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(appDelegate.webRTCManager)
                .environment(appDelegate.inputManager)
                .environment(appDelegate.ocrManager)
                .environment(appDelegate.kvmDeviceManager)
                .environment(appDelegate.sessionRecovery)
                .environment(appDelegate.powerProfile)
                #if os(macOS)
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                #endif
                .onOpenURL { url in
                    _ = appDelegate.kvmDeviceManager.handleURL(url)
                }
        }
        #if os(macOS)
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unifiedCompact)
        .windowResizability(.automatic)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    NotificationCenter.default.post(name: .overlookOpenSettings, object: nil)
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            WindowSizeCommands()
            CleanViewCommands()
            InputModeCommands()
        }
        #endif
    }
}

extension Notification.Name {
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

struct CleanViewCommands: Commands {
    @FocusedBinding(\.cleanView) private var isCleanView: Bool?

    var body: some Commands {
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

struct InputModeCommands: Commands {
    @FocusedBinding(\.viewOnlyMode) private var isViewOnly: Bool?

    var body: some Commands {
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

#endif

@MainActor
final class AppDelegate: NSObject {
#if canImport(WebRTC)
    let webRTCManager = WebRTCManager(makeVideoView: { MetalVideoView(frame: .zero) })
#else
    let webRTCManager = WebRTCManager()
#endif
    let inputManager = InputManager()
    let ocrManager = OCRManager()
    let kvmDeviceManager = KVMDeviceManager()
    let sessionRecovery = SessionRecovery()
    let powerProfile = PowerProfile()

    override init() {
        super.init()
        let manager = kvmDeviceManager
        AppDependencyManager.shared.add(dependency: manager)
    }
}

#if os(macOS)
extension AppDelegate: NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Configure app for KVM control
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        return .terminateNow
    }
}
#else
extension AppDelegate: UIApplicationDelegate {}
#endif
