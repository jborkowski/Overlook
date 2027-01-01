import Foundation

@main
struct AppIntentsTests {
    @MainActor static func main() {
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
            precondition(actual == expected, "Expected \(expected) for \(raw), got \(String(describing: actual))")
            precondition(OverlookURL.action(from: url) == .connect(expected), "Expected .connect(\(expected)) for \(raw)")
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
            precondition(action == .disconnect(expected), "Expected .disconnect(\(String(describing: expected))) for \(raw), got \(String(describing: action))")
            precondition(OverlookURL.target(from: url) == nil, "Expected nil connect target for \(raw)")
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
            precondition(actual == nil, "Expected nil for \(raw), got \(String(describing: actual))")
            precondition(OverlookURL.action(from: url) == nil, "Expected nil action for \(raw)")
        }

        // Device lookup & open request precedence
        let suite = "Overlook.AppIntents.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let manager = KVMDeviceManager(deviceDefaults: defaults, credentials: TestCredentials())

        let rizo = manager.saveManualDevice(host: "rizokvm.rhinoceros-ray.ts.net", port: 443, customName: "RizoKVM")
        let sol = manager.saveManualDevice(host: "solkvm.rhinoceros-ray.ts.net", port: 443, customName: "SolKVM")
        manager.setAutomaticConnection(to: rizo)

        precondition(manager.savedDevices.count == 2)
        precondition(manager.device(matchingQuery: "rizokvm.rhinoceros-ray.ts.net:443")?.id == rizo.id)
        precondition(manager.device(matchingQuery: "rizokvm")?.id == rizo.id)
        precondition(manager.device(matchingQuery: "SOLKVM")?.id == sol.id)
        precondition(manager.device(matchingQuery: "solkvm.rhinoceros-ray.ts.net")?.id == sol.id)
        precondition(manager.device(matchingQuery: "missing") == nil)

        // Requesting an explicit open suppresses automatic startup connection.
        precondition(manager.requestOpen(url: URL(string: "overlook://connect/SolKVM")!))
        precondition(manager.takeStartupDevice() == nil)
        let pending = manager.takeOpenRequest()
        precondition(pending?.id == sol.id)
        precondition(manager.takeOpenRequest() == nil)
        precondition(!manager.requestOpen(url: URL(string: "overlook://connect/NonExistent")!))
        precondition(manager.openRequest == nil)

        // Cold launch in the opposite order: auto-connect starts before the URL arrives.
        let startupManager = KVMDeviceManager(deviceDefaults: defaults, credentials: TestCredentials())
        precondition(startupManager.takeStartupDevice()?.id == rizo.id)
        let startupAttempt = startupManager.beginConnectionAttempt()!
        precondition(startupManager.handleURL(URL(string: "overlook://connect/SolKVM")!))
        precondition(startupManager.takeOpenRequest() == nil)
        precondition(startupManager.openRequest?.device.id == sol.id)
        startupManager.endConnectionAttempt(startupAttempt)
        precondition(startupManager.takeOpenRequest()?.id == sol.id)
        precondition(startupManager.takeOpenRequest() == nil)

        // A Shortcut can also queue an explicit open during a non-startup attempt.
        let attempt = manager.beginConnectionAttempt()!
        manager.requestOpen(sol)
        let queued = manager.openRequest
        precondition(manager.takeOpenRequest() == nil)
        precondition(manager.openRequest == queued)
        manager.endConnectionAttempt(attempt)
        precondition(manager.takeOpenRequest()?.id == sol.id)
        precondition(manager.takeOpenRequest() == nil)

        // Ambiguous short hostname must not guess.
        _ = manager.saveManualDevice(host: "kvm.alpha.ts.net", port: 443, customName: "Alpha")
        _ = manager.saveManualDevice(host: "kvm.beta.ts.net", port: 443, customName: "Beta")
        precondition(manager.device(matchingQuery: "kvm") == nil)
        precondition(manager.device(matchingQuery: "kvm.beta.ts.net")?.displayName == "Beta")

        // Entity & Spotlight attributes
        let entity = KVMDeviceEntity(device: rizo)
        precondition(entity.id == "rizokvm.rhinoceros-ray.ts.net:443")
        precondition(entity.name == "RizoKVM")
        precondition(entity.address == "rizokvm.rhinoceros-ray.ts.net:443")
        let attrs = entity.attributeSet
        precondition(attrs.displayName == "RizoKVM")
        precondition(attrs.contentDescription == "rizokvm.rhinoceros-ray.ts.net:443")
        precondition(attrs.keywords?.contains("RizoKVM") == true)
        precondition(attrs.keywords?.contains("rizokvm.rhinoceros-ray.ts.net") == true)

        // Disconnect URL routing, open-request cancellation, and targeting
        precondition(!manager.shouldDisconnect(for: nil))
        precondition(!manager.shouldDisconnect(for: rizo))
        manager.connectedDevice = rizo
        precondition(manager.shouldDisconnect(for: nil))
        precondition(manager.shouldDisconnect(for: rizo))
        precondition(!manager.shouldDisconnect(for: sol))
        manager.connectedDevice = nil

        precondition(manager.handleURL(URL(string: "overlook://disconnect")!))
        let anyDisconnect = manager.takeDisconnectRequest()
        precondition(anyDisconnect != nil && anyDisconnect?.target == nil)
        precondition(manager.takeDisconnectRequest() == nil)

        precondition(manager.handleURL(URL(string: "overlook://disconnect/SolKVM")!))
        let solDisconnect = manager.disconnectRequest
        precondition(solDisconnect?.target?.id == sol.id)
        precondition(!manager.handleURL(URL(string: "overlook://disconnect/NonExistent")!))
        precondition(manager.disconnectRequest == solDisconnect)
        precondition(manager.takeDisconnectRequest()?.target?.id == sol.id)

        precondition(manager.handleURL(URL(string: "overlook://connect/SolKVM")!))
        precondition(manager.handleURL(URL(string: "overlook://disconnect/RizoKVM")!))
        precondition(manager.openRequest?.device.id == sol.id)
        precondition(manager.takeDisconnectRequest()?.target?.id == rizo.id)
        precondition(manager.handleURL(URL(string: "overlook://disconnect/SolKVM")!))
        precondition(manager.openRequest == nil)
        precondition(manager.takeDisconnectRequest()?.target?.id == sol.id)
        precondition(manager.handleURL(URL(string: "overlook://connect/RizoKVM")!))
        precondition(manager.handleURL(URL(string: "overlook://disconnect")!))
        precondition(manager.openRequest == nil)
        precondition(manager.takeDisconnectRequest()?.target == nil)

        print("AppIntents URL parsing, device matching, open/disconnect routing and Spotlight entity passed.")
    }
}
