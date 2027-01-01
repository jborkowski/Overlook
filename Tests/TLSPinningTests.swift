import Foundation

@main
struct TLSPinningTests {
    static func main() {
        let suite = "Overlook.TLSPinningTests.\(UUID().uuidString)"
        let otherSuite = "Overlook.TLSPinningTests.Other.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let otherDefaults = UserDefaults(suiteName: otherSuite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            otherDefaults.removePersistentDomain(forName: otherSuite)
        }

        let uniqueHost = "tlspin-\(UUID().uuidString).local"
        let fpA = "00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF"
        let fpB = "FF:EE:DD:CC:BB:AA:99:88:77:66:55:44:33:22:11:00"

        // Isolation from .standard and other suites
        precondition(DeviceCertificatePins.pin(host: uniqueHost, port: 443, defaults: defaults) == nil)
        precondition(DeviceCertificatePins.pin(host: uniqueHost, port: 443) == nil)

        DeviceCertificatePins.setPin(fpA, host: uniqueHost, port: 443, defaults: defaults)
        precondition(DeviceCertificatePins.pin(host: uniqueHost, port: 443, defaults: defaults) == fpA)
        precondition(DeviceCertificatePins.pin(host: uniqueHost, port: 443, defaults: otherDefaults) == nil)
        precondition(DeviceCertificatePins.pin(host: uniqueHost, port: 443) == nil)

        // Case-insensitive host matching and port sensitivity
        precondition(DeviceCertificatePins.pin(host: uniqueHost.uppercased(), port: 443, defaults: defaults) == fpA)
        precondition(DeviceCertificatePins.pin(host: uniqueHost, port: 8443, defaults: defaults) == nil)
        precondition(DeviceCertificatePins.sameAddress(host: uniqueHost, port: 443, as: uniqueHost.uppercased(), port: 443))
        precondition(!DeviceCertificatePins.sameAddress(host: uniqueHost, port: 443, as: uniqueHost, port: 8443))
        precondition(!DeviceCertificatePins.sameAddress(host: uniqueHost, port: 443, as: "other.local", port: 443))

        // shortForm
        precondition(DeviceCertificatePins.shortForm(fpA) == "00:11:22:33…CC:DD:EE:FF")
        let shortFP = "AA:BB:CC:DD:EE:FF:00:11"
        precondition(DeviceCertificatePins.shortForm(shortFP) == shortFP)

        // DeviceCertificateMismatch.concerns(_:)
        let mismatch = DeviceCertificateMismatch(
            host: uniqueHost,
            port: 443,
            pinnedFingerprint: fpA,
            presentedFingerprint: fpB
        )
        let matchingDevice = KVMDevice(
            id: "dev-1",
            name: "Test KVM",
            host: uniqueHost.uppercased(),
            port: 443,
            type: .glinetComet,
            authToken: "",
            capabilities: []
        )
        let wrongPortDevice = KVMDevice(
            id: "dev-2",
            name: "Test KVM 8443",
            host: uniqueHost,
            port: 8443,
            type: .glinetComet,
            authToken: "",
            capabilities: []
        )
        let wrongHostDevice = KVMDevice(
            id: "dev-3",
            name: "Other KVM",
            host: "other.local",
            port: 443,
            type: .glinetComet,
            authToken: "",
            capabilities: []
        )
        precondition(mismatch.concerns(matchingDevice))
        precondition(!mismatch.concerns(wrongPortDevice))
        precondition(!mismatch.concerns(wrongHostDevice))

        // DeviceTLSDelegate TOFU accept-then-mismatch (unpinned host)
        let tofuHost = "tofu-\(UUID().uuidString).local"
        let tofuDelegate = DeviceTLSDelegate(host: tofuHost, port: 443, defaults: defaults)
        precondition(tofuDelegate.observedFingerprint == nil)
        precondition(tofuDelegate.mismatch == nil)
        precondition(tofuDelegate.accept(fpA, host: tofuHost, port: 443))
        precondition(tofuDelegate.observedFingerprint == fpA)
        precondition(tofuDelegate.mismatch == nil)
        // Repeating the same cert succeeds
        precondition(tofuDelegate.accept(fpA, host: tofuHost, port: 443))
        precondition(tofuDelegate.mismatch == nil)
        // Different cert in the same session fails and records mismatch
        precondition(!tofuDelegate.accept(fpB, host: tofuHost, port: 443))
        precondition(tofuDelegate.mismatch?.pinnedFingerprint == fpA)
        precondition(tofuDelegate.mismatch?.presentedFingerprint == fpB)
        precondition(tofuDelegate.mismatch?.concerns(KVMDevice(
            id: "tofu",
            name: "TOFU",
            host: tofuHost.uppercased(),
            port: 443,
            type: .glinetComet,
            authToken: "",
            capabilities: []
        )) == true)
        // TOFU alone did not persist a pin
        precondition(DeviceCertificatePins.pin(host: tofuHost, port: 443, defaults: defaults) == nil)

        // DeviceTLSDelegate against an already pinned cert (case-insensitive)
        let pinnedDelegate = DeviceTLSDelegate(host: uniqueHost.uppercased(), port: 443, defaults: defaults)
        precondition(pinnedDelegate.accept(fpA, host: uniqueHost.uppercased(), port: 443))
        precondition(pinnedDelegate.mismatch == nil)
        precondition(!pinnedDelegate.accept(fpB, host: uniqueHost.uppercased(), port: 443))
        precondition(pinnedDelegate.mismatch?.pinnedFingerprint == fpA)
        precondition(pinnedDelegate.mismatch?.presentedFingerprint == fpB)

        // A different suite does not see the pin and can TOFU-accept fpB
        let isolatedDelegate = DeviceTLSDelegate(host: uniqueHost, port: 443, defaults: otherDefaults)
        precondition(isolatedDelegate.accept(fpB, host: uniqueHost, port: 443))
        precondition(isolatedDelegate.observedFingerprint == fpB)
        precondition(isolatedDelegate.mismatch == nil)

        // removePin clears only the matching entry in the given suite
        DeviceCertificatePins.removePin(host: uniqueHost.uppercased(), port: 443, from: defaults)
        precondition(DeviceCertificatePins.pin(host: uniqueHost, port: 443, defaults: defaults) == nil)
        let afterRemoveDelegate = DeviceTLSDelegate(host: uniqueHost, port: 443, defaults: defaults)
        precondition(afterRemoveDelegate.accept(fpB, host: uniqueHost, port: 443))
        precondition(afterRemoveDelegate.observedFingerprint == fpB)
        precondition(afterRemoveDelegate.mismatch == nil)

        // Verify .standard remained untouched throughout
        precondition(DeviceCertificatePins.pin(host: uniqueHost, port: 443) == nil)
        precondition(DeviceCertificatePins.pin(host: tofuHost, port: 443) == nil)

        print("TLS pinning passed UserDefaults isolation, case-insensitive lookup, shortForm, mismatch matching, and TOFU accept/mismatch.")
    }
}
