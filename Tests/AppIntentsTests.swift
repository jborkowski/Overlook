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
        }

        let invalidURLs = [
            "https://connect?target=RizoKVM",
            "overlook://connect",
            "overlook://connect/",
            "overlook://connect?target=%20%20",
            "overlook://connect/a/b",
            "overlook://foo/bar",
        ]
        for raw in invalidURLs {
            let url = URL(string: raw)!
            let actual = OverlookURL.target(from: url)
            precondition(actual == nil, "Expected nil for \(raw), got \(String(describing: actual))")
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

        print("AppIntents URL parsing, device matching, open-request precedence and Spotlight entity passed.")
    }
}
