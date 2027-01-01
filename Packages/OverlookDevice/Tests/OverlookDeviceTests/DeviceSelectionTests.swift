import Foundation
import OverlookDevice
import OverlookFoundation
import Testing

@Suite
struct DeviceSelectionTests {
    @MainActor
    @Test func selectionRenamingAndAudioPreferences() async {
        func device(_ id: String, _ host: String, port: Int = 443) -> KVMDevice {
            KVMDevice(id: id, name: id, host: host, port: port, type: .glinetComet,
                      authToken: "", capabilities: [])
        }
        let first = device("saved-a", "a.example")
        let second = device("saved-b", "b.example")
        let discovered = device("discovered-b", second.host)
        let otherPort = device("other-port", second.host, port: 8443)
        var renamed = second
        renamed.name = "Updated name"

        #expect(KVMDevice.selection(in: [], preferring: nil) == nil)
        #expect(KVMDevice.selection(in: [], preferring: second) == nil)
        #expect(KVMDevice.selection(in: [first, second], preferring: nil) == first)
        #expect(KVMDevice.selection(in: [discovered, first], preferring: nil) == discovered)
        #expect(KVMDevice.selection(in: [first, second], preferring: second) == second)
        #expect(KVMDevice.selection(in: [discovered, renamed], preferring: second)?.name == renamed.name)
        #expect(KVMDevice.selection(in: [first, discovered], preferring: second) == discovered)
        #expect(KVMDevice.selection(in: [first, otherPort], preferring: second) == first)
        #expect(KVMDevice.selection(in: [first], preferring: second) == first)
        #expect(KVMAddress("KVM.local", port: "")?.host == "kvm.local")
        #expect(KVMAddress("https://kvm.local:8443/", port: "443")?.port == 8443)
        #expect(KVMAddress("192.0.2.1", port: "443")?.port == 443)
        #expect(KVMAddress("[::1]:8443", port: "443")?.port == 8443)
        for value in ["", "host:0", "host:99999", "host:not-a-port", "https://name:password@host", "host/path"] {
            #expect(KVMAddress(value, port: "443") == nil)
        }
        let suite = "Overlook.DeviceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = TestCredentials()
        let freshAudio = ConnectionAudioPreferences()
        #expect(!freshAudio.playback && !freshAudio.microphone && freshAudio.volume == 1)
        #expect(ConnectionAudioPreferences.load(for: second, from: defaults) == freshAudio)
        let rememberedAudio = ConnectionAudioPreferences(playback: true, microphone: true, volume: 0.37)
        rememberedAudio.save(for: second, in: defaults)
        let sameAddress = device("another-id", second.host.uppercased())
        #expect(ConnectionAudioPreferences.load(for: sameAddress, from: UserDefaults(suiteName: suite)!) == rememberedAudio)
        #expect(ConnectionAudioPreferences.load(for: otherPort, from: defaults) == freshAudio)
        #expect(ConnectionAudioPreferences.load(for: first, from: defaults) == freshAudio)
        // The Settings toggle and the next connection must see the same value.
        var settings = ConnectionAudioSettings(defaults: defaults)
        settings.update(for: nil, microphone: true)
        #expect(settings.preferences(for: nil).microphone && settings.preferences(for: first).microphone)
        settings.select(first)
        #expect(!settings.hasPendingChanges && settings.preferences(for: first).microphone)
        settings.update(for: first, microphone: false)
        #expect(!settings.preferences(for: first).microphone)
        settings.select(first) // connect after explicitly disabling the microphone
        #expect(!settings.preferences(for: first).microphone)
        #expect(!ConnectionAudioPreferences.load(for: first, from: defaults).microphone)

        // A per-device edit can arrive before SwiftUI reports its selection change.
        settings.update(for: nil, microphone: true, volume: 0.6)
        settings.update(for: first, microphone: false)
        settings.select(first)
        let savedAudio = ConnectionAudioPreferences.load(for: first, from: defaults)
        #expect(!savedAudio.microphone && savedAudio.volume == 0.6)
        #expect(settings.preferences(for: second) == rememberedAudio)
        settings.update(for: nil, microphone: false)
        settings.select(second) // direct menu-bar connection
        #expect(settings.preferences(for: second) == .init(playback: true, microphone: false, volume: 0.37))
        #expect(ConnectionAudioPreferences.load(for: second, from: defaults) == settings.preferences(for: second))
        settings.update(for: nil, playback: false)
        settings.update(for: second, playback: true)
        settings.select(second)
        #expect(settings.preferences(for: second).playback && !settings.hasPendingChanges)

        let silent = ConnectionAudioPreferences(playback: false, microphone: false, volume: 0)
        silent.save(for: second, in: defaults)
        #expect(ConnectionAudioPreferences.load(for: renamed, from: defaults) == silent)
        defaults.set(Data("invalid".utf8), forKey: first.audioPreferenceKey)
        #expect(ConnectionAudioPreferences.load(for: first, from: defaults) == freshAudio)
        let manager = KVMDeviceManager(deviceDefaults: defaults, credentials: credentials)
        manager.connectedDevice = first
        manager.availableDevices = [first, discovered]
        let saved = manager.saveManualDevice(host: second.host, port: 443)
        #expect(saved.name == discovered.name)
        #expect(manager.connectedDevice == first)
        #expect(manager.glkvmClient == nil)
        manager.setPasteKeymap("de", for: saved)
        let duplicate = manager.saveManualDevice(host: second.host.uppercased(), port: 443)
        #expect(duplicate.id == saved.id && duplicate.pasteKeymap == "de")
        let alternate = manager.saveManualDevice(host: second.host, port: 8443)
        #expect(alternate.id != saved.id)
        let loaded = KVMDeviceManager(deviceDefaults: defaults, credentials: credentials)
        #expect(loaded.availableDevices.count == 2 && loaded.availableDevices.contains(saved))
        #expect(loaded.connectedDevice == nil)
        manager.connectedDevice = duplicate
        let named = manager.renameDevice(discovered, to: "  Office 💻  ")
        #expect(named.displayName == "Office 💻" && named.name == discovered.name)
        #expect(named.id == saved.id && named.pasteKeymap == "de")
        #expect(manager.connectedDevice?.displayName == named.displayName)
        #expect(manager.connectedDevice?.id == saved.id && manager.glkvmClient == nil)
        #expect(manager.availableDevices.first { $0.id == alternate.id }?.customName == nil)
        let manual = manager.addManualDevice(host: second.host.uppercased(), port: 443, type: .glinetComet)
        #expect(manual.id == saved.id && manual.displayName == named.displayName)
        let again = manager.saveManualDevice(host: second.host, port: 443, customName: "   ")
        #expect(again.displayName == named.displayName)
        manager.setPasteKeymap("fr", for: again)
        let another = manager.saveManualDevice(host: second.host, port: 8443, customName: " Lab\nKVM ")
        #expect(another.displayName == "Lab KVM" && another.id == alternate.id)
        #expect(manager.connectedDevice?.displayName == named.displayName)
        let reopened = KVMDeviceManager(deviceDefaults: defaults, credentials: credentials)
        #expect(reopened.availableDevices.count == 2)
        #expect(reopened.availableDevices.first { $0.id == saved.id }?.customName == named.customName)
        #expect(reopened.availableDevices.first { $0.id == saved.id }?.pasteKeymap == "fr")
        let hyphenated = reopened.renameDevice(named, to: "demo-pc")
        #expect(reopened.renameDevice(named, to: "demo-pc").id == saved.id)
        let confirmed = KVMDeviceManager(deviceDefaults: defaults, credentials: credentials)
        #expect(confirmed.availableDevices.count == 2)
        #expect(confirmed.availableDevices.first { $0.id == hyphenated.id }?.displayName == "demo-pc")
        let cleared = reopened.renameDevice(named, to: "\n  ")
        #expect(cleared.displayName == discovered.name && cleared.customName == nil)
        #expect(KVMDeviceManager(deviceDefaults: defaults, credentials: credentials).availableDevices.first { $0.id == saved.id }?.customName == nil)

        // A pre-alias record can still hold a token awaiting Keychain migration. A rename is local metadata only.
        let legacy = #"[{"host":"legacy.example","port":443,"name":"Original","type":"glinet_comet","authToken":"test-only","capabilities":[],"pasteKeymap":"de"}]"#
        let key = "overlook.saved_devices.v1"
        defaults.set(Data(legacy.utf8), forKey: key)
        let legacyManager = KVMDeviceManager(deviceDefaults: defaults, credentials: credentials)
        let old = legacyManager.availableDevices[0]
        #expect(old.customName == nil && old.displayName == "Original")
        let renamedLegacy = legacyManager.saveManualDevice(host: old.host, port: old.port, customName: "Main PC")
        #expect(renamedLegacy.id == old.id && renamedLegacy.displayName == "Main PC")
        let restored = KVMDeviceManager(deviceDefaults: defaults, credentials: credentials).availableDevices[0]
        #expect(restored.authToken == "test-only" && restored.pasteKeymap == "de" && restored.host == old.host)
        #expect(KVMError.authenticationFailed.passwordPromptMessage(for: restored, prefilled: false).contains("Main PC (legacy.example:443)"))
    }

    @MainActor
    @Test func automaticConnections() async {
        let credentials = TestCredentials()
        let suite = "Overlook.StartupTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        func launch() -> KVMDeviceManager { KVMDeviceManager(deviceDefaults: defaults, credentials: credentials) }

        let empty = launch()
        #expect(empty.takeStartupDevice() == nil)
        let desk = empty.saveManualDevice(host: "desk.invalid", port: 443, customName: "demo-pc")
        #expect(empty.takeStartupDevice() == nil)
        let single = launch()
        #expect(single.takeStartupDevice()?.displayName == "demo-pc")
        #expect(single.takeStartupDevice() == nil)

        let lab = single.saveManualDevice(host: desk.host, port: 8443, customName: "lab")
        single.connectedDevice = desk
        single.setAutomaticConnection(to: lab)
        #expect(single.connectedDevice?.id == desk.id)
        #expect(!single.automaticallyConnects(to: desk) && single.automaticallyConnects(to: lab))
        let next = launch()
        #expect(next.takeStartupDevice()?.port == 8443)
        next.disconnectFromDevice()
        #expect(next.takeStartupDevice() == nil)
        next.setAutomaticConnection(to: nil)
        #expect(launch().takeStartupDevice() == nil)
        #expect(RemoteKeyboardShortcuts.save(nil, for: .paste, connection: lab.connectionString, in: defaults) == nil)
        #expect(RemoteKeyboardShortcuts.load(for: lab.connectionString, from: defaults)[.paste] == nil)
        let pins = "overlook.certificate_pins.v1"
        defaults.set(["desk.invalid:443": "desk", "desk.invalid:8443": "lab"], forKey: pins)
        await next.forgetDevice(lab).value
        let firstDeletes = await credentials.deleted
        #expect(firstDeletes == [
            "auth-token desk.invalid:8443",
            "password desk.invalid:8443",
            "remote-login-password desk.invalid:8443",
        ])
        #expect(defaults.dictionary(forKey: pins) as? [String: String] == ["desk.invalid:443": "desk"])
        #expect(RemoteKeyboardShortcuts.load(for: lab.connectionString, from: defaults)[.paste] == RemoteKeyboardAction.paste.defaultShortcut)
        #expect(launch().takeStartupDevice() == nil)

        // Migrate an existing installation with one saved KVM, including after a rename.
        defaults.removeObject(forKey: "overlook.connectOnLaunch.v1")
        let migrated = launch()
        _ = migrated.renameDevice(desk, to: "studio-pc")
        #expect(migrated.automaticallyConnects(to: desk))
        #expect(launch().takeStartupDevice()?.displayName == "studio-pc")
        // More than one pre-existing device requires a choice.
        let other = migrated.saveManualDevice(host: "other.invalid", port: 443)
        defaults.removeObject(forKey: "overlook.connectOnLaunch.v1")
        let multiple = launch()
        #expect(multiple.takeStartupDevice() == nil)
        multiple.setAutomaticConnection(to: other)

        // A manual connection can start from the menu bar before the first window appears.
        let manual = launch()
        let first = manual.beginConnectionAttempt()!
        #expect(manual.beginConnectionAttempt() == nil && manual.takeStartupDevice() == nil)
        manual.disconnectFromDevice()
        #expect(!manual.isCurrentAttempt(first) && !manual.isStartingConnection)
        let replacement = manual.beginConnectionAttempt()!
        manual.endConnectionAttempt(first)
        #expect(manual.isCurrentAttempt(replacement) && manual.isStartingConnection)
        manual.endConnectionAttempt(replacement)
        #expect(!manual.isStartingConnection)
        await manual.forgetDevice(other).value
        let allDeletes = await credentials.deleted
        #expect(allDeletes == firstDeletes + [
            "auth-token other.invalid:443",
            "password other.invalid:443",
            "remote-login-password other.invalid:443",
        ])
        #expect(!manual.automaticallyConnects(to: desk))
        #expect(launch().takeStartupDevice() == nil)

        var discovered = other
        discovered.id = "discovered-again"
        manual.availableDevices.append(discovered)
        #expect(launch().takeStartupDevice() == nil)
        manual.setAutomaticConnection(to: discovered)
        let savedDiscovery = launch().takeStartupDevice()
        #expect(savedDiscovery?.id.hasPrefix("saved-") == true && savedDiscovery?.host == discovered.host)
        let busy = launch()
        busy.connectedDevice = desk
        #expect(busy.takeStartupDevice() == nil)
        busy.disconnectFromDevice()
        #expect(busy.takeStartupDevice() == nil)
    }

    @MainActor
    @Test func remoteLoginAndPasteKeymapPersistence() async {
        let store = InMemoryDeviceCredentials()
        let suite = "Overlook.RemoteLoginTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        func launch() -> KVMDeviceManager { KVMDeviceManager(deviceDefaults: defaults, credentials: store) }

        let manager = launch()
        let desk = manager.saveManualDevice(host: "login-desk.invalid", port: 443, customName: "Desk")
        let lab = manager.saveManualDevice(host: "login-desk.invalid", port: 8443, customName: "Lab")

        // Remote login password defaults to absent and saves verbatim (preserving whitespace).
        #expect(!manager.hasSavedRemoteLoginPassword(for: desk))
        let initialSecret = await manager.savedRemoteLoginPassword(for: desk)
        #expect(initialSecret == nil)
        let secret = "  pass word! \t "
        let savedSecret = await manager.saveRemoteLoginPassword(secret, for: desk)
        #expect(savedSecret)
        #expect(manager.hasSavedRemoteLoginPassword(for: desk))
        #expect(!manager.hasSavedRemoteLoginPassword(for: lab))
        let readDeskSecret = await manager.savedRemoteLoginPassword(for: desk)
        let readLabSecret = await manager.savedRemoteLoginPassword(for: lab)
        #expect(readDeskSecret == secret)
        #expect(readLabSecret == nil)
        let storedRemote = await store.storedValue(.remoteLoginPassword, account: "login-desk.invalid:443")
        let storedLogin = await store.storedValue(.password, account: "login-desk.invalid:443")
        #expect(storedRemote == secret)
        #expect(storedLogin == nil)

        // Failed Keychain write does not mark the password as saved.
        await store.setFailSaves(true)
        let failedSave = await manager.saveRemoteLoginPassword("other-secret", for: lab)
        #expect(!failedSave)
        #expect(!manager.hasSavedRemoteLoginPassword(for: lab))
        await store.setFailSaves(false)

        // Reloading a manager restores saved keys via refreshSavedRemoteLoginPasswordKeys().
        let reopened = launch()
        #expect(!reopened.hasSavedRemoteLoginPassword(for: desk))
        await reopened.refreshSavedRemoteLoginPasswordKeys()
        #expect(reopened.hasSavedRemoteLoginPassword(for: desk))
        #expect(!reopened.hasSavedRemoteLoginPassword(for: lab))
        let reopenedSecret = await reopened.savedRemoteLoginPassword(for: desk)
        #expect(reopenedSecret == secret)

        // Saving an empty password clears the saved secret and returns false.
        let clearedSave = await reopened.saveRemoteLoginPassword("", for: desk)
        #expect(!clearedSave)
        #expect(!reopened.hasSavedRemoteLoginPassword(for: desk))
        let afterEmptySave = await reopened.savedRemoteLoginPassword(for: desk)
        #expect(afterEmptySave == nil)
        let deletedAfterEmpty = await store.deletedEntries()
        #expect(deletedAfterEmpty.contains("remote-login-password login-desk.invalid:443"))

        // Explicit forgetRemoteLoginPassword deletes the secret and clears cached keys.
        let savedAgain = await reopened.saveRemoteLoginPassword("another-pass", for: desk)
        #expect(savedAgain)
        #expect(reopened.hasSavedRemoteLoginPassword(for: desk))
        await reopened.forgetRemoteLoginPassword(for: desk).value
        #expect(!reopened.hasSavedRemoteLoginPassword(for: desk))
        let afterForgetRemote = await reopened.savedRemoteLoginPassword(for: desk)
        #expect(afterForgetRemote == nil)

        // Press-Return toggle defaults to false and persists per host:port.
        #expect(!reopened.remoteLoginPressReturn(for: desk))
        #expect(!reopened.remoteLoginPressReturn(for: lab))
        reopened.setRemoteLoginPressReturn(true, for: desk)
        #expect(reopened.remoteLoginPressReturn(for: desk))
        #expect(!reopened.remoteLoginPressReturn(for: lab))
        let afterPressReturn = launch()
        #expect(afterPressReturn.remoteLoginPressReturn(for: desk))
        #expect(!afterPressReturn.remoteLoginPressReturn(for: lab))
        afterPressReturn.setRemoteLoginPressReturn(false, for: desk)
        #expect(!launch().remoteLoginPressReturn(for: desk))

        // pasteKeymap persists across relaunch, hydrates manual/discovered entries, and clears on nil/"".
        afterPressReturn.setPasteKeymap("colemak", for: desk)
        #expect(afterPressReturn.availableDevices.first { $0.id == desk.id }?.pasteKeymap == "colemak")
        let afterKeymap = launch()
        #expect(afterKeymap.availableDevices.first { $0.id == desk.id }?.pasteKeymap == "colemak")
        afterKeymap.connectedDevice = afterKeymap.availableDevices.first { $0.id == desk.id }
        afterKeymap.setPasteKeymap("", for: desk)
        #expect(afterKeymap.connectedDevice?.pasteKeymap == nil)
        #expect(launch().availableDevices.first { $0.id == desk.id }?.pasteKeymap == nil)

        // forgetDevice cleans up remote-login-password, pressReturn, and pasteKeymap together.
        let beforeForget = launch()
        let savedForForget = await beforeForget.saveRemoteLoginPassword("stay-safe", for: desk)
        #expect(savedForForget)
        beforeForget.setRemoteLoginPressReturn(true, for: desk)
        beforeForget.setPasteKeymap("de", for: desk)
        await store.clearDeletes()
        await beforeForget.forgetDevice(desk).value
        let deletes = await store.deletedEntries()
        #expect(deletes == [
            "auth-token login-desk.invalid:443",
            "password login-desk.invalid:443",
            "remote-login-password login-desk.invalid:443",
        ])
        let afterForget = launch()
        await afterForget.refreshSavedRemoteLoginPasswordKeys()
        #expect(!afterForget.hasSavedRemoteLoginPassword(for: desk))
        #expect(!afterForget.remoteLoginPressReturn(for: desk))
        let readded = afterForget.saveManualDevice(host: desk.host, port: desk.port)
        #expect(readded.pasteKeymap == nil)
    }
}

private actor InMemoryDeviceCredentials: DeviceCredentialStoring {
    private var values: [String: String] = [:]
    private var deleted: [String] = []
    private var failSaves = false

    private func storageKey(_ kind: Kind, account: String) -> String {
        "\(kind.rawValue) \(account)"
    }

    func setFailSaves(_ fail: Bool) {
        failSaves = fail
    }

    func storedValue(_ kind: Kind, account: String) -> String? {
        values[storageKey(kind, account: account)]
    }

    func deletedEntries() -> [String] { deleted }
    func clearDeletes() { deleted.removeAll() }

    func read(_ kind: Kind, account: String) -> String? {
        values[storageKey(kind, account: account)]
    }

    func save(_ value: String, as kind: Kind, account: String) -> Bool {
        guard !failSaves else { return false }
        values[storageKey(kind, account: account)] = value
        return true
    }

    func delete(_ kind: Kind, account: String) {
        let key = storageKey(kind, account: account)
        values.removeValue(forKey: key)
        deleted.append(key)
    }

    func accounts(of kind: Kind) -> Set<String> {
        let prefix = "\(kind.rawValue) "
        return Set(values.keys.compactMap { key in
            guard key.hasPrefix(prefix) else { return nil }
            return String(key.dropFirst(prefix.count))
        })
    }
}
