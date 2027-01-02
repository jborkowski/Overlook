import AppIntents
import SwiftUI
import OverlookFoundation
import OverlookDevice
import OverlookInput
import OverlookOCR
import OverlookStreaming
import OverlookUI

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
                #elseif os(visionOS)
                .onChange(of: appDelegate.kvmDeviceManager.savedDevices.map {
                    SessionMachine(id: $0.connectionString.lowercased(), name: $0.displayName)
                }, initial: true) { _, machines in
                    SessionMachine.publish(machines)
                }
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
            ShortcutBarCommands()
        }
        #elseif os(visionOS)
        .defaultSize(width: 1280, height: 760)
        .windowResizability(.contentMinSize)
        #endif
    }
}

@MainActor
final class AppDelegate: NSObject {
    let webRTCManager = WebRTCManager(makeVideoView: { MetalVideoView(frame: .zero) })
    let inputManager = InputManager()
    let ocrManager = OCRManager()
    let kvmDeviceManager = KVMDeviceManager()
    let sessionRecovery = SessionRecovery()
    let powerProfile = PowerProfile()

    override init() {
        super.init()
        let manager = kvmDeviceManager
        AppDependencyManager.shared.add(dependency: manager)
        #if os(visionOS)
        AppDependencyManager.shared.add(dependency: ToggleSessionIntent.Actions { address in
            manager.toggleSession(at: address)
        })
        #endif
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
