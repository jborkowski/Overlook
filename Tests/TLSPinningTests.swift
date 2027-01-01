import Foundation
import Security

@main
struct TLSPinningTests {
    @MainActor static func main() {
        testInstallationCredentialLifetime()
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

        print("TLS pinning and installation credential lifetime passed.")
    }

    @MainActor private static func testInstallationCredentialLifetime() {
        let suite = "Overlook.CredentialInstallation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = "kvm.local"
        let port = 443
        let account = "\(host):\(port)"
        let kinds: [DeviceCredentialStore.Kind] = [.authToken, .password, .remoteLoginPassword]
        func service(_ store: DeviceCredentialStore, _ kind: DeviceCredentialStore.Kind, account: String?) -> String {
            let query = store.baseQuery(kind, account: account, dataProtection: true)
            precondition(query[kSecAttrAccount as String] as? String == account)
            return query[kSecAttrService as String] as! String
        }

        // Model the Keychain using the service and account from its actual query.
        DeviceCertificatePins.setPin("first-installation-pin", host: host, port: port, defaults: defaults)
        let original = DeviceCredentialStore(installationDefaults: defaults)
        var keychain: [String: [String: String]] = [:]
        for kind in kinds {
            keychain[service(original, kind, account: account), default: [:]][account] = kind.rawValue
        }
        precondition(keychain.count == kinds.count)
        let sameInstallation = DeviceCredentialStore(installationDefaults: UserDefaults(suiteName: suite)!)
        for kind in kinds {
            precondition(keychain[service(sameInstallation, kind, account: account)]?[account] == kind.rawValue)
        }

        // Uninstall clears defaults (and the pin) but leaves these old credentials behind.
        defaults.removePersistentDomain(forName: suite)
        let freshDefaults = UserDefaults(suiteName: suite)!
        precondition(DeviceCertificatePins.pin(host: host, port: port, defaults: freshDefaults) == nil)
        let reinstalled = DeviceCredentialStore(installationDefaults: freshDefaults)
        for kind in kinds {
            precondition(keychain[service(reinstalled, kind, account: account)]?[account] == nil)
            precondition(keychain[service(reinstalled, kind, account: nil)] == nil)
            precondition(keychain[service(original, kind, account: account)]?[account] == kind.rawValue)
            #if os(macOS)
            let bundleID = Bundle.main.bundleIdentifier ?? "me.thebo.Overlook"
            precondition(service(DeviceCredentialStore(), kind, account: account) == "\(bundleID).\(kind.rawValue)")
            #endif
        }
    }
}
