import Foundation
import OverlookFoundation
import Testing

struct PowerProfileTests {
    private struct StubError: Error {}

    @Test @MainActor
    func policyThrottleLifecycleAndActivity() async {
        let suiteName = "overlook.power.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let profile = PowerProfile(defaults: defaults, observeSystem: false)

        // Default opt-in toggle and policy states.
        #expect(!profile.throttleKVMOnLowPower)
        profile.setStateForTesting(lowPower: false, thermalState: .nominal, onBattery: false)
        #expect(!profile.isConstrained)
        #expect(!profile.reduceVisualEffects)
        #expect(profile.statsPollInterval == 2.0)
        #expect(!profile.prefersLowPowerMouseRate)
        #expect(!profile.shouldThrottleKVM)

        profile.setStateForTesting(lowPower: false, thermalState: .fair, onBattery: true)
        #expect(!profile.isConstrained)
        #expect(!profile.reduceVisualEffects)
        #expect(profile.statsPollInterval == 2.0)
        #expect(profile.prefersLowPowerMouseRate)
        #expect(!profile.shouldThrottleKVM)

        profile.setStateForTesting(lowPower: true, thermalState: .nominal, onBattery: false)
        #expect(profile.isConstrained)
        #expect(profile.reduceVisualEffects)
        #expect(profile.statsPollInterval == 5.0)
        #expect(profile.prefersLowPowerMouseRate)
        #expect(!profile.shouldThrottleKVM)

        // UserDefaults persistence for opt-in KVM throttling.
        profile.throttleKVMOnLowPower = true
        #expect(profile.shouldThrottleKVM)
        #expect(defaults.bool(forKey: PowerProfile.throttleKVMKey))
        let reloaded = PowerProfile(defaults: defaults, observeSystem: false)
        #expect(reloaded.throttleKVMOnLowPower)

        profile.setStateForTesting(lowPower: false, thermalState: .serious, onBattery: false)
        #expect(profile.isConstrained)
        #expect(profile.statsPollInterval == 5.0)
        #expect(profile.shouldThrottleKVM)

        profile.setStateForTesting(lowPower: false, thermalState: .critical, onBattery: false)
        #expect(profile.isConstrained)
        #expect(profile.shouldThrottleKVM)

        // Pure throttling parameter calculations.
        #expect(PowerProfile.throttledParams(currentFps: 60, currentBitrate: 8000, thermalState: .nominal, lowPower: false) == nil)
        #expect(PowerProfile.throttledParams(currentFps: 60, currentBitrate: 8000, thermalState: .fair, lowPower: false) == nil)
        #expect(PowerProfile.throttledParams(currentFps: 60, currentBitrate: 8000, thermalState: .nominal, lowPower: true) == [
            "desired_fps": "30",
            "h264_bitrate": "2000",
        ])
        #expect(PowerProfile.throttledParams(currentFps: 60, currentBitrate: 1500, thermalState: .nominal, lowPower: true) == [
            "desired_fps": "30",
        ])
        #expect(PowerProfile.throttledParams(currentFps: 24, currentBitrate: 1500, thermalState: .nominal, lowPower: true) == nil)
        #expect(PowerProfile.throttledParams(currentFps: 60, currentBitrate: 8000, thermalState: .serious, lowPower: false) == [
            "desired_fps": "30",
            "h264_bitrate": "2000",
        ])
        #expect(PowerProfile.throttledParams(currentFps: 60, currentBitrate: 8000, thermalState: .critical, lowPower: false) == [
            "desired_fps": "15",
            "h264_bitrate": "1000",
        ])
        #expect(PowerProfile.throttledParams(currentFps: 15, currentBitrate: 1000, thermalState: .critical, lowPower: true) == nil)

        let baseline = PowerProfile.StreamerThrottleSnapshot(desiredFps: 60, h264Bitrate: 8000)
        #expect(PowerProfile.restoreParams(for: baseline) == [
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
        #expect(profile.appliedThrottleSnapshot == nil)

        // Opt-out prevents throttling even when constrained.
        profile.throttleKVMOnLowPower = false
        await profile.applyKVMThrottleIfNeeded(
            readState: { deviceState },
            applyParams: { params in applied.append(params) }
        )
        #expect(applied.isEmpty)
        #expect(profile.appliedThrottleSnapshot == nil)

        // First successful throttle captures baseline.
        profile.throttleKVMOnLowPower = true
        await profile.applyKVMThrottleIfNeeded(
            readState: { deviceState },
            applyParams: { params in
                applied.append(params)
                deviceState = .init(desiredFps: 30, h264Bitrate: 2000)
            }
        )
        #expect(profile.appliedThrottleSnapshot == baseline)
        #expect(applied == [["desired_fps": "30", "h264_bitrate": "2000"]])

        // Repeated throttle at same level is a no-op.
        await profile.applyKVMThrottleIfNeeded(
            readState: { deviceState },
            applyParams: { params in applied.append(params) }
        )
        #expect(applied.count == 1)
        #expect(profile.appliedThrottleSnapshot == baseline)

        // Failed escalation preserves the original baseline snapshot.
        profile.setStateForTesting(lowPower: true, thermalState: .critical, onBattery: false)
        await profile.applyKVMThrottleIfNeeded(
            readState: { deviceState },
            applyParams: { _ in throw StubError() }
        )
        #expect(profile.appliedThrottleSnapshot == baseline)

        // Successful escalation clamps further without overwriting baseline.
        await profile.applyKVMThrottleIfNeeded(
            readState: { deviceState },
            applyParams: { params in
                applied.append(params)
                deviceState = .init(desiredFps: 15, h264Bitrate: 1000)
            }
        )
        #expect(profile.appliedThrottleSnapshot == baseline)
        #expect(applied.last == ["desired_fps": "15", "h264_bitrate": "1000"])

        // Restore sends the original baseline and clears snapshot; second restore is a no-op.
        await profile.restoreKVMThrottleIfNeeded { params in
            applied.append(params)
        }
        #expect(applied.last == ["desired_fps": "60", "h264_bitrate": "8000"])
        #expect(profile.appliedThrottleSnapshot == nil)
        let countAfterRestore = applied.count
        await profile.restoreKVMThrottleIfNeeded { params in
            applied.append(params)
        }
        #expect(applied.count == countAfterRestore)

        // App Nap activity management is idempotent.
        #expect(!profile.isStreamActivityActive)
        profile.setActiveStream(true)
        #expect(profile.isStreamActivityActive)
        profile.setActiveStream(true)
        #expect(profile.isStreamActivityActive)
        profile.setActiveStream(false)
        #expect(!profile.isStreamActivityActive)
        profile.setActiveStream(false)
        #expect(!profile.isStreamActivityActive)
    }

    @Test @MainActor
    func throttleSessionIsolationAndRestoreRetry() async {
        let suiteName = "overlook.power.tests.session.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let profile = PowerProfile(defaults: defaults, observeSystem: false)
        profile.throttleKVMOnLowPower = true
        profile.setStateForTesting(lowPower: false, thermalState: .serious, onBattery: false)

        let clientA = NSObject()
        let clientB = NSObject()
        let sessionA = ObjectIdentifier(clientA)
        let sessionB = ObjectIdentifier(clientB)
        let baselineA = PowerProfile.StreamerThrottleSnapshot(desiredFps: 60, h264Bitrate: 8000)
        let baselineB = PowerProfile.StreamerThrottleSnapshot(desiredFps: 50, h264Bitrate: 6000)

        var appliedA: [[String: String]] = []
        var appliedB: [[String: String]] = []

        // Stale readState does not apply params or store a snapshot.
        var stillCurrent = true
        await profile.applyKVMThrottleIfNeeded(
            session: sessionA,
            isCurrent: { stillCurrent },
            readState: {
                stillCurrent = false
                return baselineA
            },
            applyParams: { appliedA.append($0) }
        )
        #expect(appliedA.isEmpty)
        #expect(profile.appliedThrottleSnapshot == nil)

        // Apply on session A records baseline A.
        await profile.applyKVMThrottleIfNeeded(
            session: sessionA,
            isCurrent: { true },
            readState: { baselineA },
            applyParams: { appliedA.append($0) }
        )
        #expect(profile.appliedThrottleSnapshot == baselineA)

        // Wrong session cannot restore or pop session A's snapshot.
        await profile.restoreKVMThrottleIfNeeded(
            session: sessionB,
            isCurrent: { true },
            applyParams: { appliedB.append($0) }
        )
        #expect(appliedB.isEmpty)
        #expect(profile.appliedThrottleSnapshot == baselineA)
        #expect(profile.takeThrottleSnapshot(for: sessionB) == nil)
        #expect(profile.appliedThrottleSnapshot == baselineA)

        // Failed restore while still connected keeps snapshot for retry.
        await profile.restoreKVMThrottleIfNeeded(
            session: sessionA,
            isCurrent: { true },
            applyParams: { _ in throw StubError() }
        )
        #expect(profile.appliedThrottleSnapshot == baselineA)

        // Retry restore succeeds and clears snapshot.
        await profile.restoreKVMThrottleIfNeeded(
            session: sessionA,
            isCurrent: { true },
            applyParams: { appliedA.append($0) }
        )
        #expect(appliedA.last == ["desired_fps": "60", "h264_bitrate": "8000"])
        #expect(profile.appliedThrottleSnapshot == nil)

        // Failed restore when session disconnects mid-flight clears snapshot.
        await profile.applyKVMThrottleIfNeeded(
            session: sessionA,
            isCurrent: { true },
            readState: { baselineA },
            applyParams: { appliedA.append($0) }
        )
        #expect(profile.appliedThrottleSnapshot == baselineA)
        var connectedA = true
        await profile.restoreKVMThrottleIfNeeded(
            session: sessionA,
            isCurrent: { connectedA },
            applyParams: { _ in
                connectedA = false
                throw StubError()
            }
        )
        #expect(profile.appliedThrottleSnapshot == nil)

        // Applying on session B replaces any leftover snapshot from session A.
        await profile.applyKVMThrottleIfNeeded(
            session: sessionA,
            isCurrent: { true },
            readState: { baselineA },
            applyParams: { appliedA.append($0) }
        )
        await profile.applyKVMThrottleIfNeeded(
            session: sessionB,
            isCurrent: { true },
            readState: { baselineB },
            applyParams: { appliedB.append($0) }
        )
        #expect(profile.appliedThrottleSnapshot == baselineB)
        #expect(profile.takeThrottleSnapshot(for: sessionA) == nil)
        #expect(profile.takeThrottleSnapshot(for: sessionB) == baselineB)
        #expect(profile.appliedThrottleSnapshot == nil)
    }

    @Test @MainActor
    func thermalPressurePolicy() {
        let suiteName = "overlook.power.tests.thermal.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let profile = PowerProfile(defaults: defaults, observeSystem: false)

        // Default thermalState parameter treats .nominal as unconstrained.
        profile.setStateForTesting(lowPower: false, onBattery: false)
        #expect(profile.thermalState == .nominal)
        #expect(!profile.isConstrained)
        #expect(!profile.reduceVisualEffects)
        #expect(profile.statsPollInterval == 2.0)
        #expect(!profile.prefersLowPowerMouseRate)
        #expect(!profile.shouldThrottleKVM)

        // .fair remains unconstrained.
        profile.setStateForTesting(lowPower: false, thermalState: .fair, onBattery: false)
        #expect(profile.thermalState == .fair)
        #expect(!profile.isConstrained)
        #expect(!profile.reduceVisualEffects)
        #expect(profile.statsPollInterval == 2.0)
        #expect(!profile.prefersLowPowerMouseRate)
        #expect(!profile.shouldThrottleKVM)

        // .serious and .critical elevate pressure without Low Power Mode or battery.
        for state in [ProcessInfo.ThermalState.serious, .critical] {
            profile.throttleKVMOnLowPower = false
            profile.setStateForTesting(lowPower: false, thermalState: state, onBattery: false)
            #expect(profile.thermalState == state)
            #expect(profile.isConstrained)
            #expect(profile.reduceVisualEffects)
            #expect(profile.statsPollInterval == 5.0)
            #expect(profile.prefersLowPowerMouseRate)
            #expect(!profile.shouldThrottleKVM)

            profile.throttleKVMOnLowPower = true
            #expect(profile.shouldThrottleKVM)
        }
    }
}
