import Foundation
import OverlookDevice
import Security
import Testing

@Suite
struct TLSPinningTests {
    @MainActor
    @Test func pinStorageMatchingAndDelegateTOFU() {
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
        #expect(DeviceCertificatePins.pin(host: uniqueHost, port: 443, defaults: defaults) == nil)
        #expect(DeviceCertificatePins.pin(host: uniqueHost, port: 443) == nil)

        DeviceCertificatePins.setPin(fpA, host: uniqueHost, port: 443, defaults: defaults)
        #expect(DeviceCertificatePins.pin(host: uniqueHost, port: 443, defaults: defaults) == fpA)
        #expect(DeviceCertificatePins.pin(host: uniqueHost, port: 443, defaults: otherDefaults) == nil)
        #expect(DeviceCertificatePins.pin(host: uniqueHost, port: 443) == nil)

        // Case-insensitive host matching and port sensitivity
        #expect(DeviceCertificatePins.pin(host: uniqueHost.uppercased(), port: 443, defaults: defaults) == fpA)
        #expect(DeviceCertificatePins.pin(host: uniqueHost, port: 8443, defaults: defaults) == nil)
        #expect(DeviceCertificatePins.sameAddress(host: uniqueHost, port: 443, as: uniqueHost.uppercased(), port: 443))
        #expect(!DeviceCertificatePins.sameAddress(host: uniqueHost, port: 443, as: uniqueHost, port: 8443))
        #expect(!DeviceCertificatePins.sameAddress(host: uniqueHost, port: 443, as: "other.local", port: 443))

        // shortForm
        #expect(DeviceCertificatePins.shortForm(fpA) == "00:11:22:33…CC:DD:EE:FF")
        let shortFP = "AA:BB:CC:DD:EE:FF:00:11"
        #expect(DeviceCertificatePins.shortForm(shortFP) == shortFP)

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
        #expect(mismatch.concerns(matchingDevice))
        #expect(!mismatch.concerns(wrongPortDevice))
        #expect(!mismatch.concerns(wrongHostDevice))

        // DeviceTLSDelegate TOFU accept-then-mismatch (unpinned host)
        let tofuHost = "tofu-\(UUID().uuidString).local"
        let tofuDelegate = DeviceTLSDelegate(host: tofuHost, port: 443, defaults: defaults)
        #expect(tofuDelegate.observedFingerprint == nil)
        #expect(tofuDelegate.mismatch == nil)
        #expect(tofuDelegate.accept(fpA, host: tofuHost, port: 443))
        #expect(tofuDelegate.observedFingerprint == fpA)
        #expect(tofuDelegate.mismatch == nil)
        // Repeating the same cert succeeds
        #expect(tofuDelegate.accept(fpA, host: tofuHost, port: 443))
        #expect(tofuDelegate.mismatch == nil)
        // Different cert in the same session fails and records mismatch
        #expect(!tofuDelegate.accept(fpB, host: tofuHost, port: 443))
        #expect(tofuDelegate.mismatch?.pinnedFingerprint == fpA)
        #expect(tofuDelegate.mismatch?.presentedFingerprint == fpB)
        #expect(tofuDelegate.mismatch?.concerns(KVMDevice(
            id: "tofu",
            name: "TOFU",
            host: tofuHost.uppercased(),
            port: 443,
            type: .glinetComet,
            authToken: "",
            capabilities: []
        )) == true)
        // TOFU alone did not persist a pin
        #expect(DeviceCertificatePins.pin(host: tofuHost, port: 443, defaults: defaults) == nil)

        // DeviceTLSDelegate against an already pinned cert (case-insensitive)
        let pinnedDelegate = DeviceTLSDelegate(host: uniqueHost.uppercased(), port: 443, defaults: defaults)
        #expect(pinnedDelegate.accept(fpA, host: uniqueHost.uppercased(), port: 443))
        #expect(pinnedDelegate.mismatch == nil)
        #expect(!pinnedDelegate.accept(fpB, host: uniqueHost.uppercased(), port: 443))
        #expect(pinnedDelegate.mismatch?.pinnedFingerprint == fpA)
        #expect(pinnedDelegate.mismatch?.presentedFingerprint == fpB)

        // A different suite does not see the pin and can TOFU-accept fpB
        let isolatedDelegate = DeviceTLSDelegate(host: uniqueHost, port: 443, defaults: otherDefaults)
        #expect(isolatedDelegate.accept(fpB, host: uniqueHost, port: 443))
        #expect(isolatedDelegate.observedFingerprint == fpB)
        #expect(isolatedDelegate.mismatch == nil)

        // removePin clears only the matching entry in the given suite
        DeviceCertificatePins.removePin(host: uniqueHost.uppercased(), port: 443, from: defaults)
        #expect(DeviceCertificatePins.pin(host: uniqueHost, port: 443, defaults: defaults) == nil)
        let afterRemoveDelegate = DeviceTLSDelegate(host: uniqueHost, port: 443, defaults: defaults)
        #expect(afterRemoveDelegate.accept(fpB, host: uniqueHost, port: 443))
        #expect(afterRemoveDelegate.observedFingerprint == fpB)
        #expect(afterRemoveDelegate.mismatch == nil)

        // Verify .standard remained untouched throughout
        #expect(DeviceCertificatePins.pin(host: uniqueHost, port: 443) == nil)
        #expect(DeviceCertificatePins.pin(host: tofuHost, port: 443) == nil)
    }

    @MainActor
    @Test func installationCredentialLifetime() {
        let suite = "Overlook.CredentialInstallation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = "kvm.local"
        let port = 443
        let account = "\(host):\(port)"
        let kinds: [DeviceCredentialStore.Kind] = [.authToken, .password, .remoteLoginPassword]
        func service(_ store: DeviceCredentialStore, _ kind: DeviceCredentialStore.Kind, account: String?) -> String {
            let query = store.baseQuery(kind, account: account, dataProtection: true)
            #expect(query[kSecAttrAccount as String] as? String == account)
            return query[kSecAttrService as String] as! String
        }

        // Model the Keychain using the service and account from its actual query.
        DeviceCertificatePins.setPin("first-installation-pin", host: host, port: port, defaults: defaults)
        let original = DeviceCredentialStore(installationDefaults: defaults)
        var keychain: [String: [String: String]] = [:]
        for kind in kinds {
            keychain[service(original, kind, account: account), default: [:]][account] = kind.rawValue
        }
        #expect(keychain.count == kinds.count)
        let sameInstallation = DeviceCredentialStore(installationDefaults: UserDefaults(suiteName: suite)!)
        for kind in kinds {
            #expect(keychain[service(sameInstallation, kind, account: account)]?[account] == kind.rawValue)
        }

        // Uninstall clears defaults (and the pin) but leaves these old credentials behind.
        defaults.removePersistentDomain(forName: suite)
        let freshDefaults = UserDefaults(suiteName: suite)!
        #expect(DeviceCertificatePins.pin(host: host, port: port, defaults: freshDefaults) == nil)
        let reinstalled = DeviceCredentialStore(installationDefaults: freshDefaults)
        for kind in kinds {
            #expect(keychain[service(reinstalled, kind, account: account)]?[account] == nil)
            #expect(keychain[service(reinstalled, kind, account: nil)] == nil)
            #expect(keychain[service(original, kind, account: account)]?[account] == kind.rawValue)
            #if os(macOS)
            let bundleID = Bundle.main.bundleIdentifier ?? "me.thebo.Overlook"
            #expect(service(DeviceCredentialStore(), kind, account: account) == "\(bundleID).\(kind.rawValue)")
            #endif
        }
    }
}
