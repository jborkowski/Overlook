import Foundation
import OverlookDevice
import Testing

@Suite
struct AppIntentsTests {
    @MainActor
    @Test func urlParsingDeviceMatchingRoutingAndSpotlightEntity() {
        // URL parsing
        let validURLs: [(String, String)] = [
            ("overlook://connect?target=RizoKVM", "RizoKVM"),
            ("overlook://connect?host=solkvm.rhinoceros-ray.ts.net:443", "solkvm.rhinoceros-ray.ts.net:443"),
            ("overlook://connect?device=Office%20PC", "Office PC"),
            ("overlook://connect/RizoKVM", "RizoKVM"),
            ("overlook://connect/rizokvm.ts.net:443", "rizokvm.ts.net:443"),
            ("overlook://connect/Office%20PC", "Office PC"),
            ("overlook://RizoKVM", "RizoKVM"),
            ("OVERLOOK://rizokvm.ts.net:8443", "rizokvm.ts.net:8443"),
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
            ("overlook://disconnect/RizoKVM", "RizoKVM"),
            ("overlook://disconnect?target=RizoKVM", "RizoKVM"),
            ("overlook://disconnect?host=solkvm.rhinoceros-ray.ts.net:443", "solkvm.rhinoceros-ray.ts.net:443"),
            ("overlook://disconnect?device=Office%20PC", "Office PC"),
            ("OVERLOOK://DISCONNECT/RizoKVM", "RizoKVM"),
        ]
        for (raw, expected) in validDisconnectURLs {
            let url = URL(string: raw)!
            let action = OverlookURL.action(from: url)
            #expect(action == .disconnect(expected), "Expected .disconnect(\(String(describing: expected))) for \(raw), got \(String(describing: action))")
            #expect(OverlookURL.target(from: url) == nil, "Expected nil connect target for \(raw)")
        }

        let invalidURLs = [
            "https://connect?target=RizoKVM",
            "overlook://connect",
            "overlook://connect/",
            "overlook://connect?target=%20%20",
            "overlook://connect/a/b",
            "overlook://foo/bar",
            "overlook://disconnect?target=%20%20",
            "overlook://disconnect/a/b",
            "https://disconnect/RizoKVM",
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

        let rizo = manager.saveManualDevice(host: "rizokvm.rhinoceros-ray.ts.net", port: 443, customName: "RizoKVM")
        let sol = manager.saveManualDevice(host: "solkvm.rhinoceros-ray.ts.net", port: 443, customName: "SolKVM")
        manager.setAutomaticConnection(to: rizo)

        #expect(manager.savedDevices.count == 2)
        #expect(manager.device(matchingQuery: "rizokvm.rhinoceros-ray.ts.net:443")?.id == rizo.id)
        #expect(manager.device(matchingQuery: "rizokvm")?.id == rizo.id)
        #expect(manager.device(matchingQuery: "SOLKVM")?.id == sol.id)
        #expect(manager.device(matchingQuery: "solkvm.rhinoceros-ray.ts.net")?.id == sol.id)
        #expect(manager.device(matchingQuery: "missing") == nil)

        // Requesting an explicit open suppresses automatic startup connection.
        #expect(manager.requestOpen(url: URL(string: "overlook://connect/SolKVM")!))
        #expect(manager.takeStartupDevice() == nil)
        let pending = manager.takeOpenRequest()
        #expect(pending?.id == sol.id)
        #expect(manager.takeOpenRequest() == nil)
        #expect(!manager.requestOpen(url: URL(string: "overlook://connect/NonExistent")!))
        #expect(manager.openRequest == nil)

        // Cold launch in the opposite order: auto-connect starts before the URL arrives.
        let startupManager = KVMDeviceManager(deviceDefaults: defaults, credentials: TestCredentials())
        #expect(startupManager.takeStartupDevice()?.id == rizo.id)
        let startupAttempt = startupManager.beginConnectionAttempt()!
        #expect(startupManager.handleURL(URL(string: "overlook://connect/SolKVM")!))
        #expect(startupManager.takeOpenRequest() == nil)
        #expect(startupManager.openRequest?.device.id == sol.id)
        startupManager.endConnectionAttempt(startupAttempt)
        #expect(startupManager.takeOpenRequest()?.id == sol.id)
        #expect(startupManager.takeOpenRequest() == nil)

        // A Shortcut can also queue an explicit open during a non-startup attempt.
        let attempt = manager.beginConnectionAttempt()!
        manager.requestOpen(sol)
        let queued = manager.openRequest
        #expect(manager.takeOpenRequest() == nil)
        #expect(manager.openRequest == queued)
        manager.endConnectionAttempt(attempt)
        #expect(manager.takeOpenRequest()?.id == sol.id)
        #expect(manager.takeOpenRequest() == nil)

        // Ambiguous short hostname must not guess.
        _ = manager.saveManualDevice(host: "kvm.alpha.ts.net", port: 443, customName: "Alpha")
        _ = manager.saveManualDevice(host: "kvm.beta.ts.net", port: 443, customName: "Beta")
        #expect(manager.device(matchingQuery: "kvm") == nil)
        #expect(manager.device(matchingQuery: "kvm.beta.ts.net")?.displayName == "Beta")

        // Entity & Spotlight attributes
        let entity = KVMDeviceEntity(device: rizo)
        #expect(entity.id == "rizokvm.rhinoceros-ray.ts.net:443")
        #expect(entity.name == "RizoKVM")
        #expect(entity.address == "rizokvm.rhinoceros-ray.ts.net:443")
        let attrs = entity.attributeSet
        #expect(attrs.displayName == "RizoKVM")
        #expect(attrs.contentDescription == "rizokvm.rhinoceros-ray.ts.net:443")
        #expect(attrs.keywords?.contains("RizoKVM") == true)
        #expect(attrs.keywords?.contains("rizokvm.rhinoceros-ray.ts.net") == true)

        // Disconnect URL routing, open-request cancellation, and targeting
        #expect(!manager.shouldDisconnect(for: nil))
        #expect(!manager.shouldDisconnect(for: rizo))
        manager.connectedDevice = rizo
        #expect(manager.shouldDisconnect(for: nil))
        #expect(manager.shouldDisconnect(for: rizo))
        #expect(!manager.shouldDisconnect(for: sol))
        manager.connectedDevice = nil

        #expect(manager.handleURL(URL(string: "overlook://disconnect")!))
        let anyDisconnect = manager.takeDisconnectRequest()
        #expect(anyDisconnect != nil && anyDisconnect?.target == nil)
        #expect(manager.takeDisconnectRequest() == nil)

        #expect(manager.handleURL(URL(string: "overlook://disconnect/SolKVM")!))
        let solDisconnect = manager.disconnectRequest
        #expect(solDisconnect?.target?.id == sol.id)
        #expect(!manager.handleURL(URL(string: "overlook://disconnect/NonExistent")!))
        #expect(manager.disconnectRequest == solDisconnect)
        #expect(manager.takeDisconnectRequest()?.target?.id == sol.id)

        #expect(manager.handleURL(URL(string: "overlook://connect/SolKVM")!))
        #expect(manager.handleURL(URL(string: "overlook://disconnect/RizoKVM")!))
        #expect(manager.openRequest?.device.id == sol.id)
        #expect(manager.takeDisconnectRequest()?.target?.id == rizo.id)
        #expect(manager.handleURL(URL(string: "overlook://disconnect/SolKVM")!))
        #expect(manager.openRequest == nil)
        #expect(manager.takeDisconnectRequest()?.target?.id == sol.id)
        #expect(manager.handleURL(URL(string: "overlook://connect/RizoKVM")!))
        #expect(manager.handleURL(URL(string: "overlook://disconnect")!))
        #expect(manager.openRequest == nil)
        #expect(manager.takeDisconnectRequest()?.target == nil)

        // Cold-launch disconnect suppresses auto-connect; explicit open clears stale disconnect.
        let coldDisconnectManager = KVMDeviceManager(deviceDefaults: defaults, credentials: TestCredentials())
        #expect(coldDisconnectManager.handleURL(URL(string: "overlook://disconnect")!))
        #expect(coldDisconnectManager.takeStartupDevice() == nil)
        #expect(coldDisconnectManager.disconnectRequest != nil)
        #expect(coldDisconnectManager.handleURL(URL(string: "overlook://connect/SolKVM")!))
        #expect(coldDisconnectManager.disconnectRequest == nil)
        #expect(coldDisconnectManager.takeOpenRequest()?.id == sol.id)
    }
}
