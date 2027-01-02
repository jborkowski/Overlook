import Foundation
import OverlookDevice
import Testing

@Suite
struct AppIntentsTests {
    @MainActor
    @Test func sessionSwitchUsesCurrentConnectionAndSavedAddress() throws {
        let suite = "Overlook.SessionSwitch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = KVMDeviceManager(deviceDefaults: defaults, credentials: TestCredentials())
        let desk = manager.saveManualDevice(host: "desk.local", port: 443, customName: "Desk")
        let lab = manager.saveManualDevice(host: "desk.local", port: 8443, customName: "Lab")

        manager.toggleSession(at: lab.connectionString)
        #expect(manager.takeOpenRequest()?.id == lab.id)
        manager.connectedDevice = desk
        manager.toggleSession(at: lab.connectionString)
        #expect(manager.takeDisconnectRequest() == nil)
        #expect(manager.takeOpenRequest()?.id == lab.id)

        manager.connectedDevice = lab
        let attempt = try #require(manager.beginConnectionAttempt())
        manager.toggleSession(at: lab.connectionString)
        #expect(manager.takeDisconnectRequest() == nil)
        manager.endConnectionAttempt(attempt)
        manager.toggleSession(at: lab.connectionString)
        #expect(manager.takeDisconnectRequest()?.target?.id == lab.id)

        manager.connectedDevice = nil
        manager.forgetDevice(lab)
        manager.toggleSession(at: lab.connectionString)
        #expect(manager.takeOpenRequest() == nil)
    }

    @MainActor
    @Test func urlParsingDeviceMatchingRoutingAndSpotlightEntity() {
        // URL parsing
        let validURLs: [(String, String)] = [
            ("overlook://connect?target=DeskKVM", "DeskKVM"),
            ("overlook://connect?host=labkvm.example.ts.net:443", "labkvm.example.ts.net:443"),
            ("overlook://connect?device=Office%20PC", "Office PC"),
            ("overlook://connect/DeskKVM", "DeskKVM"),
            ("overlook://connect/deskkvm.ts.net:443", "deskkvm.ts.net:443"),
            ("overlook://connect/Office%20PC", "Office PC"),
            ("overlook://DeskKVM", "DeskKVM"),
            ("OVERLOOK://deskkvm.ts.net:8443", "deskkvm.ts.net:8443"),
        ]
        for (raw, expected) in validURLs {
            let url = URL(string: raw)!
            let actual = OverlookURL.target(from: url)
            #expect(actual == expected, "Expected \(expected) for \(raw), got \(String(describing: actual))")
            #expect(OverlookURL.action(from: url) == .connect(expected), "Expected .connect(\(expected)) for \(raw)")
        }

        let validDisconnectURLs: [(String, String?)] = [
            ("overlook://disconnect", nil),
            ("overlook://disconnect/", nil),
            ("overlook://disconnect/DeskKVM", "DeskKVM"),
            ("overlook://disconnect?target=DeskKVM", "DeskKVM"),
            ("overlook://disconnect?host=labkvm.example.ts.net:443", "labkvm.example.ts.net:443"),
            ("overlook://disconnect?device=Office%20PC", "Office PC"),
            ("OVERLOOK://DISCONNECT/DeskKVM", "DeskKVM"),
        ]
        for (raw, expected) in validDisconnectURLs {
            let url = URL(string: raw)!
            let action = OverlookURL.action(from: url)
            #expect(action == .disconnect(expected), "Expected .disconnect(\(String(describing: expected))) for \(raw), got \(String(describing: action))")
            #expect(OverlookURL.target(from: url) == nil, "Expected nil connect target for \(raw)")
        }

        let invalidURLs = [
            "https://connect?target=DeskKVM",
            "overlook://connect",
            "overlook://connect/",
            "overlook://connect?target=%20%20",
            "overlook://connect/a/b",
            "overlook://foo/bar",
            "overlook://disconnect?target=%20%20",
            "overlook://disconnect/a/b",
            "https://disconnect/DeskKVM",
        ]
        for raw in invalidURLs {
            let url = URL(string: raw)!
            let actual = OverlookURL.target(from: url)
            #expect(actual == nil, "Expected nil for \(raw), got \(String(describing: actual))")
            #expect(OverlookURL.action(from: url) == nil, "Expected nil action for \(raw)")
        }

        // Device lookup & open request precedence
        let suite = "Overlook.AppIntents.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = KVMDeviceManager(deviceDefaults: defaults, credentials: TestCredentials())

        let desk = manager.saveManualDevice(host: "deskkvm.example.ts.net", port: 443, customName: "DeskKVM")
        let lab = manager.saveManualDevice(host: "labkvm.example.ts.net", port: 443, customName: "LabKVM")
        manager.setAutomaticConnection(to: desk)

        #expect(manager.savedDevices.count == 2)
        #expect(manager.device(matchingQuery: "deskkvm.example.ts.net:443")?.id == desk.id)
        #expect(manager.device(matchingQuery: "deskkvm")?.id == desk.id)
        #expect(manager.device(matchingQuery: "LABKVM")?.id == lab.id)
        #expect(manager.device(matchingQuery: "labkvm.example.ts.net")?.id == lab.id)
        #expect(manager.device(matchingQuery: "missing") == nil)

        // Requesting an explicit open suppresses automatic startup connection.
        #expect(manager.requestOpen(url: URL(string: "overlook://connect/LabKVM")!))
        #expect(manager.takeStartupDevice() == nil)
        let pending = manager.takeOpenRequest()
        #expect(pending?.id == lab.id)
        #expect(manager.takeOpenRequest() == nil)
        #expect(!manager.requestOpen(url: URL(string: "overlook://connect/NonExistent")!))
        #expect(manager.openRequest == nil)

        // Cold launch in the opposite order: auto-connect starts before the URL arrives.
        let startupManager = KVMDeviceManager(deviceDefaults: defaults, credentials: TestCredentials())
        #expect(startupManager.takeStartupDevice()?.id == desk.id)
        let startupAttempt = startupManager.beginConnectionAttempt()!
        #expect(startupManager.handleURL(URL(string: "overlook://connect/LabKVM")!))
        #expect(startupManager.takeOpenRequest() == nil)
        #expect(startupManager.openRequest?.device.id == lab.id)
        startupManager.endConnectionAttempt(startupAttempt)
        #expect(startupManager.takeOpenRequest()?.id == lab.id)
        #expect(startupManager.takeOpenRequest() == nil)

        // A Shortcut can also queue an explicit open during a non-startup attempt.
        let attempt = manager.beginConnectionAttempt()!
        manager.requestOpen(lab)
        let queued = manager.openRequest
        #expect(manager.takeOpenRequest() == nil)
        #expect(manager.openRequest == queued)
        manager.endConnectionAttempt(attempt)
        #expect(manager.takeOpenRequest()?.id == lab.id)
        #expect(manager.takeOpenRequest() == nil)

        // Ambiguous short hostname must not guess.
        _ = manager.saveManualDevice(host: "kvm.alpha.ts.net", port: 443, customName: "Alpha")
        _ = manager.saveManualDevice(host: "kvm.beta.ts.net", port: 443, customName: "Beta")
        #expect(manager.device(matchingQuery: "kvm") == nil)
        #expect(manager.device(matchingQuery: "kvm.beta.ts.net")?.displayName == "Beta")

        // Entity & Spotlight attributes
        let entity = KVMDeviceEntity(device: desk)
        #expect(entity.id == "deskkvm.example.ts.net:443")
        #expect(entity.name == "DeskKVM")
        #expect(entity.address == "deskkvm.example.ts.net:443")
        let attrs = entity.attributeSet
        #expect(attrs.displayName == "DeskKVM")
        #expect(attrs.contentDescription == "deskkvm.example.ts.net:443")
        #expect(attrs.keywords?.contains("DeskKVM") == true)
        #expect(attrs.keywords?.contains("deskkvm.example.ts.net") == true)

        // Disconnect URL routing, open-request cancellation, and targeting
        #expect(!manager.shouldDisconnect(for: nil))
        #expect(!manager.shouldDisconnect(for: desk))
        manager.connectedDevice = desk
        #expect(manager.shouldDisconnect(for: nil))
        #expect(manager.shouldDisconnect(for: desk))
        #expect(!manager.shouldDisconnect(for: lab))
        manager.connectedDevice = nil

        #expect(manager.handleURL(URL(string: "overlook://disconnect")!))
        let anyDisconnect = manager.takeDisconnectRequest()
        #expect(anyDisconnect != nil && anyDisconnect?.target == nil)
        #expect(manager.takeDisconnectRequest() == nil)

        #expect(manager.handleURL(URL(string: "overlook://disconnect/LabKVM")!))
        let labDisconnect = manager.disconnectRequest
        #expect(labDisconnect?.target?.id == lab.id)
        #expect(!manager.handleURL(URL(string: "overlook://disconnect/NonExistent")!))
        #expect(manager.disconnectRequest == labDisconnect)
        #expect(manager.takeDisconnectRequest()?.target?.id == lab.id)

        #expect(manager.handleURL(URL(string: "overlook://connect/LabKVM")!))
        #expect(manager.handleURL(URL(string: "overlook://disconnect/DeskKVM")!))
        #expect(manager.openRequest?.device.id == lab.id)
        #expect(manager.takeDisconnectRequest()?.target?.id == desk.id)
        #expect(manager.handleURL(URL(string: "overlook://disconnect/LabKVM")!))
        #expect(manager.openRequest == nil)
        #expect(manager.takeDisconnectRequest()?.target?.id == lab.id)
        #expect(manager.handleURL(URL(string: "overlook://connect/DeskKVM")!))
        #expect(manager.handleURL(URL(string: "overlook://disconnect")!))
        #expect(manager.openRequest == nil)
        #expect(manager.takeDisconnectRequest()?.target == nil)

        // Cold-launch disconnect suppresses auto-connect; explicit open clears stale disconnect.
        let coldDisconnectManager = KVMDeviceManager(deviceDefaults: defaults, credentials: TestCredentials())
        #expect(coldDisconnectManager.handleURL(URL(string: "overlook://disconnect")!))
        #expect(coldDisconnectManager.takeStartupDevice() == nil)
        #expect(coldDisconnectManager.disconnectRequest != nil)
        #expect(coldDisconnectManager.handleURL(URL(string: "overlook://connect/LabKVM")!))
        #expect(coldDisconnectManager.disconnectRequest == nil)
        #expect(coldDisconnectManager.takeOpenRequest()?.id == lab.id)
    }
}
