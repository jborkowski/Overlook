import Foundation

@main
struct PowerProfileTests {
    private struct StubError: Error {}

    @MainActor static func main() async {
        let suiteName = "overlook.power.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let profile = PowerProfile(defaults: defaults, observeSystem: false)

        // Default opt-in toggle and policy states.
        precondition(!profile.throttleKVMOnLowPower)
        profile.setStateForTesting(lowPower: false, thermalState: .nominal, onBattery: false)
        precondition(!profile.isConstrained)
        precondition(!profile.reduceVisualEffects)
        precondition(profile.statsPollInterval == 2.0)
        precondition(!profile.prefersLowPowerMouseRate)
        precondition(!profile.shouldThrottleKVM)

        profile.setStateForTesting(lowPower: false, thermalState: .fair, onBattery: true)
        precondition(!profile.isConstrained)
        precondition(!profile.reduceVisualEffects)
        precondition(profile.statsPollInterval == 2.0)
        precondition(profile.prefersLowPowerMouseRate)
        precondition(!profile.shouldThrottleKVM)

        profile.setStateForTesting(lowPower: true, thermalState: .nominal, onBattery: false)
        precondition(profile.isConstrained)
        precondition(profile.reduceVisualEffects)
        precondition(profile.statsPollInterval == 5.0)
        precondition(profile.prefersLowPowerMouseRate)
        precondition(!profile.shouldThrottleKVM)

        // UserDefaults persistence for opt-in KVM throttling.
        profile.throttleKVMOnLowPower = true
        precondition(profile.shouldThrottleKVM)
        precondition(defaults.bool(forKey: PowerProfile.throttleKVMKey))
        let reloaded = PowerProfile(defaults: defaults, observeSystem: false)
        precondition(reloaded.throttleKVMOnLowPower)

        profile.setStateForTesting(lowPower: false, thermalState: .serious, onBattery: false)
        precondition(profile.isConstrained)
        precondition(profile.statsPollInterval == 5.0)
        precondition(profile.shouldThrottleKVM)

        profile.setStateForTesting(lowPower: false, thermalState: .critical, onBattery: false)
        precondition(profile.isConstrained)
        precondition(profile.shouldThrottleKVM)

        // Pure throttling parameter calculations.
        precondition(PowerProfile.throttledParams(currentFps: 60, currentBitrate: 8000, thermalState: .nominal, lowPower: false) == nil)
        precondition(PowerProfile.throttledParams(currentFps: 60, currentBitrate: 8000, thermalState: .fair, lowPower: false) == nil)
        precondition(PowerProfile.throttledParams(currentFps: 60, currentBitrate: 8000, thermalState: .nominal, lowPower: true) == [
            "desired_fps": "30",
            "h264_bitrate": "2000",
        ])
        precondition(PowerProfile.throttledParams(currentFps: 60, currentBitrate: 1500, thermalState: .nominal, lowPower: true) == [
            "desired_fps": "30",
        ])
        precondition(PowerProfile.throttledParams(currentFps: 24, currentBitrate: 1500, thermalState: .nominal, lowPower: true) == nil)
        precondition(PowerProfile.throttledParams(currentFps: 60, currentBitrate: 8000, thermalState: .serious, lowPower: false) == [
            "desired_fps": "30",
            "h264_bitrate": "2000",
        ])
        precondition(PowerProfile.throttledParams(currentFps: 60, currentBitrate: 8000, thermalState: .critical, lowPower: false) == [
            "desired_fps": "15",
            "h264_bitrate": "1000",
        ])
        precondition(PowerProfile.throttledParams(currentFps: 15, currentBitrate: 1000, thermalState: .critical, lowPower: true) == nil)

        let baseline = PowerProfile.StreamerThrottleSnapshot(desiredFps: 60, h264Bitrate: 8000)
        precondition(PowerProfile.restoreParams(for: baseline) == [
            "desired_fps": "60",
            "h264_bitrate": "8000",
        ])

        // Apply/restore lifecycle: failed first apply clears snapshot so retry works.
        var applied: [[String: String]] = []
        var deviceState = baseline
        profile.setStateForTesting(lowPower: true, thermalState: .nominal, onBattery: false)

        await profile.applyKVMThrottleIfNeeded(
            readState: { deviceState },
            applyParams: { _ in throw StubError() }
        )
        precondition(profile.appliedThrottleSnapshot == nil)

        // Opt-out prevents throttling even when constrained.
        profile.throttleKVMOnLowPower = false
        await profile.applyKVMThrottleIfNeeded(
            readState: { deviceState },
            applyParams: { params in applied.append(params) }
        )
        precondition(applied.isEmpty)
        precondition(profile.appliedThrottleSnapshot == nil)

        // First successful throttle captures baseline.
        profile.throttleKVMOnLowPower = true
        await profile.applyKVMThrottleIfNeeded(
            readState: { deviceState },
            applyParams: { params in
                applied.append(params)
                deviceState = .init(desiredFps: 30, h264Bitrate: 2000)
            }
        )
        precondition(profile.appliedThrottleSnapshot == baseline)
        precondition(applied == [["desired_fps": "30", "h264_bitrate": "2000"]])

        // Repeated throttle at same level is a no-op.
        await profile.applyKVMThrottleIfNeeded(
            readState: { deviceState },
            applyParams: { params in applied.append(params) }
        )
        precondition(applied.count == 1)
        precondition(profile.appliedThrottleSnapshot == baseline)

        // Failed escalation preserves the original baseline snapshot.
        profile.setStateForTesting(lowPower: true, thermalState: .critical, onBattery: false)
        await profile.applyKVMThrottleIfNeeded(
            readState: { deviceState },
            applyParams: { _ in throw StubError() }
        )
        precondition(profile.appliedThrottleSnapshot == baseline)

        // Successful escalation clamps further without overwriting baseline.
        await profile.applyKVMThrottleIfNeeded(
            readState: { deviceState },
            applyParams: { params in
                applied.append(params)
                deviceState = .init(desiredFps: 15, h264Bitrate: 1000)
            }
        )
        precondition(profile.appliedThrottleSnapshot == baseline)
        precondition(applied.last == ["desired_fps": "15", "h264_bitrate": "1000"])

        // Restore sends the original baseline and clears snapshot; second restore is a no-op.
        await profile.restoreKVMThrottleIfNeeded { params in
            applied.append(params)
        }
        precondition(applied.last == ["desired_fps": "60", "h264_bitrate": "8000"])
        precondition(profile.appliedThrottleSnapshot == nil)
        let countAfterRestore = applied.count
        await profile.restoreKVMThrottleIfNeeded { params in
            applied.append(params)
        }
        precondition(applied.count == countAfterRestore)

        // App Nap activity management is idempotent.
        precondition(!profile.isStreamActivityActive)
        profile.setActiveStream(true)
        precondition(profile.isStreamActivityActive)
        profile.setActiveStream(true)
        precondition(profile.isStreamActivityActive)
        profile.setActiveStream(false)
        precondition(!profile.isStreamActivityActive)
        profile.setActiveStream(false)
        precondition(!profile.isStreamActivityActive)

        print("PowerProfile tests passed.")
    }
}
