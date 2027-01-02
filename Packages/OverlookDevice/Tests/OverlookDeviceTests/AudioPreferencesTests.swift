import Foundation
import OverlookDevice
import Testing

@Suite
struct AudioPreferencesTests {
    private func makeDevice(host: String = "audio-kvm.invalid", port: Int = 443) -> KVMDevice {
        KVMDevice(
            id: "test-\(host)-\(port)",
            name: "Audio KVM",
            host: host,
            port: port,
            type: .glinetComet,
            authToken: "",
            capabilities: []
        )
    }

    @Test func legacyJSONDecodesWithoutPreferredInputUID() throws {
        let legacyJSON = Data(#"{"playback":true,"microphone":false,"volume":0.8}"#.utf8)
        let decoded = try JSONDecoder().decode(ConnectionAudioPreferences.self, from: legacyJSON)

        #expect(decoded.playback == true)
        #expect(decoded.microphone == false)
        #expect(decoded.volume == 0.8)
        #expect(decoded.preferredInputUID == nil)
        #expect(decoded.noiseCancellationMode == .off)

        let prunedModeJSON = Data(#"{"playback":true,"microphone":true,"volume":0.6,"noiseCancellationMode":"highQualityVoiceIsolation"}"#.utf8)
        let decodedPruned = try JSONDecoder().decode(ConnectionAudioPreferences.self, from: prunedModeJSON)
        #expect(decodedPruned.playback == true)
        #expect(decodedPruned.microphone == true)
        #expect(decodedPruned.volume == 0.6)
        #expect(decodedPruned.noiseCancellationMode == .off)
    }

    @Test(arguments: MicrophoneNoiseCancellationMode.allCases)
    func noiseCancellationModeRoundTripsInPreferencesAndSettings(mode: MicrophoneNoiseCancellationMode) throws {
        let prefs = ConnectionAudioPreferences(
            playback: true,
            microphone: true,
            volume: 0.75,
            preferredInputUID: "mic-1",
            noiseCancellationMode: mode
        )
        let data = try JSONEncoder().encode(prefs)
        let decoded = try JSONDecoder().decode(ConnectionAudioPreferences.self, from: data)
        #expect(decoded == prefs)
        #expect(decoded.noiseCancellationMode == mode)

        let suite = "Overlook.AudioNC.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let device = makeDevice()
        var settings = ConnectionAudioSettings(defaults: defaults)
        settings.update(for: nil, noiseCancellationMode: mode)
        #expect(settings.hasPendingChanges)
        #expect(settings.preferences(for: device).noiseCancellationMode == mode)
        settings.select(device)
        #expect(!settings.hasPendingChanges)
        #expect(ConnectionAudioPreferences.load(for: device, from: defaults).noiseCancellationMode == mode)
    }

    @Test func preferredInputUIDRoundTripsAndNormalizesEmptyStrings() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        let populated = ConnectionAudioPreferences(
            playback: true,
            microphone: true,
            volume: 0.65,
            preferredInputUID: "usb-mic-1"
        )
        let encoded = try encoder.encode(populated)
        let decoded = try decoder.decode(ConnectionAudioPreferences.self, from: encoded)
        #expect(decoded == populated)
        #expect(decoded.preferredInputUID == "usb-mic-1")

        let emptyFromInit = ConnectionAudioPreferences(
            playback: false,
            microphone: true,
            volume: 0.5,
            preferredInputUID: ""
        )
        #expect(emptyFromInit.preferredInputUID == nil)

        let emptyJSON = Data(#"{"playback":false,"microphone":true,"volume":1.5,"preferredInputUID":""}"#.utf8)
        let decodedEmpty = try decoder.decode(ConnectionAudioPreferences.self, from: emptyJSON)
        #expect(decodedEmpty.preferredInputUID == nil)

        let suite = "Overlook.AudioPrefs.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let device = makeDevice()
        #expect(device.audioPreferenceKey == "overlook.audio.connection.v1.audio-kvm.invalid:443")

        // Out-of-range volume and empty UID normalize on save/load.
        let unnormalized = ConnectionAudioPreferences(playback: true, microphone: false, volume: 1.5, preferredInputUID: "mic-uid")
        unnormalized.save(for: device, in: defaults)
        let loaded = ConnectionAudioPreferences.load(for: device, from: defaults)
        #expect(loaded == ConnectionAudioPreferences(playback: true, microphone: false, volume: 1.0, preferredInputUID: "mic-uid"))

        // Legacy payload stored directly under the per-connection key loads cleanly.
        defaults.set(Data(#"{"playback":true,"microphone":false,"volume":0.8}"#.utf8), forKey: device.audioPreferenceKey)
        let loadedLegacy = ConnectionAudioPreferences.load(for: device, from: defaults)
        #expect(loadedLegacy == ConnectionAudioPreferences(playback: true, microphone: false, volume: 0.8, preferredInputUID: nil))
    }

    @Test func connectionAudioSettingsStagesAndPersistsPreferredInputUID() throws {
        let suite = "Overlook.AudioSettings.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let deviceA = makeDevice(host: "A.Example", port: 443)
        let deviceB = makeDevice(host: "b.example", port: 8443)

        var settings = ConnectionAudioSettings(defaults: defaults)
        #expect(!settings.hasPendingChanges)

        // Stage preferredInputUID before a device is selected.
        settings.update(for: nil, microphone: true, preferredInputUID: .some("headset-uid"))
        #expect(settings.hasPendingChanges)
        #expect(settings.preferences(for: nil).preferredInputUID == "headset-uid")
        #expect(settings.preferences(for: deviceA).preferredInputUID == "headset-uid")
        #expect(ConnectionAudioPreferences.load(for: deviceA, from: defaults).preferredInputUID == nil)

        // Selecting a device flushes staged values to its UserDefaults key.
        settings.select(deviceA)
        #expect(!settings.hasPendingChanges)
        let savedA = ConnectionAudioPreferences.load(for: deviceA, from: defaults)
        #expect(savedA.microphone == true)
        #expect(savedA.preferredInputUID == "headset-uid")
        #expect(ConnectionAudioPreferences.load(for: deviceB, from: defaults) == ConnectionAudioPreferences())

        // Clearing preferredInputUID with empty string persists nil without overwriting playback/microphone.
        settings.update(for: deviceA, playback: true)
        settings.update(for: deviceA, preferredInputUID: .some(""))
        let updatedA = ConnectionAudioPreferences.load(for: deviceA, from: defaults)
        #expect(updatedA.playback == true)
        #expect(updatedA.microphone == true)
        #expect(updatedA.preferredInputUID == nil)

        // Staging an explicit clear (.some(nil)) overrides an already saved UID on select.
        ConnectionAudioPreferences(playback: true, microphone: true, volume: 0.7, preferredInputUID: "built-in").save(for: deviceB, in: defaults)
        settings.update(for: nil, preferredInputUID: .some(nil))
        #expect(settings.hasPendingChanges)
        #expect(settings.preferences(for: deviceB).preferredInputUID == nil)
        settings.select(deviceB)
        let clearedB = ConnectionAudioPreferences.load(for: deviceB, from: defaults)
        #expect(clearedB == ConnectionAudioPreferences(playback: true, microphone: true, volume: 0.7, preferredInputUID: nil))
    }

    @Test func audioFeatureFlagsDefaultsRoundTripAndLegacyDecode() throws {
        #expect(AudioFeatureFlags.defaultsKey == "overlook.audio.featureFlags.v1")

        let defaultsValue = AudioFeatureFlags()
        #expect(defaultsValue.micNoiseCancellation == true)
        #expect(defaultsValue.codeVADActivityMonitor == false)
        #expect(defaultsValue.codeVADSilenceGate == false)

        let suite = "Overlook.AudioFeatureFlags.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // Missing key loads defaults.
        #expect(AudioFeatureFlags.load(from: defaults) == defaultsValue)

        // Enabling silence gate implies activity monitor on init and save.
        let gateEnabled = AudioFeatureFlags(
            micNoiseCancellation: false,
            codeVADActivityMonitor: false,
            codeVADSilenceGate: true
        )
        #expect(gateEnabled.codeVADActivityMonitor == true)
        gateEnabled.save(in: defaults)
        let loaded = AudioFeatureFlags.load(from: defaults)
        #expect(loaded == AudioFeatureFlags(
            micNoiseCancellation: false,
            codeVADActivityMonitor: true,
            codeVADSilenceGate: true
        ))

        // Legacy empty JSON decodes to defaults.
        let legacyDecoded = try JSONDecoder().decode(AudioFeatureFlags.self, from: Data("{}".utf8))
        #expect(legacyDecoded == defaultsValue)

        // Partial JSON with gate enabled implies monitor enabled.
        let partialGateJSON = Data(#"{"codeVADSilenceGate":true}"#.utf8)
        let decodedPartial = try JSONDecoder().decode(AudioFeatureFlags.self, from: partialGateJSON)
        #expect(decodedPartial == AudioFeatureFlags(
            micNoiseCancellation: true,
            codeVADActivityMonitor: true,
            codeVADSilenceGate: true
        ))

        // Corrupt persisted payload falls back safely to defaults.
        defaults.set(Data("not-json".utf8), forKey: AudioFeatureFlags.defaultsKey)
        #expect(AudioFeatureFlags.load(from: defaults) == defaultsValue)
    }
}
