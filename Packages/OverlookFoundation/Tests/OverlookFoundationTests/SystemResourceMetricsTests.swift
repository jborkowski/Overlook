import Foundation
import Testing
@testable import OverlookFoundation

@Suite
struct SystemResourceMetricsTests {
    @Test func featureFlagDefaultsToFalse() throws {
        let suite = "Overlook.SystemMetricsFlag.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(defaults.bool(forKey: SystemMetricsFeatureFlag.storageKey) == false)
    }

    @Test func liveSamplerReturnsValidMemoryCPUAndThreads() {
        var sampler = SystemResourceSampler()
        let first = sampler.sample(isOnBattery: false)

        #expect(first.physicalFootprintBytes > 1_000_000)
        #expect(first.residentBytes > 0)
        #expect(first.systemTotalMemoryBytes > 0)
        #expect(first.activeProcessorCount >= 1)
        #expect((first.threadCount ?? 0) >= 1)
        #expect(first.cpuUsagePercent == nil)

        // Spin ~40 ms on CPU so Mach tick -> ns scaling is verified empirically.
        let clock = ContinuousClock()
        let end = clock.now.advanced(by: .milliseconds(40))
        var acc: UInt64 = 1
        while clock.now < end {
            acc = acc &* 6364136223846793005 &+ 1442695040888963407
        }
        _ = acc

        let second = sampler.sample(isOnBattery: true)
        #expect(second.isOnBattery == true)
        let cpu = second.cpuUsagePercent ?? -1
        #expect(cpu.isFinite && cpu > 10.0 && cpu < 600.0)
        if let watts = second.energyPowerWatts {
            #expect(watts.isFinite && watts >= 0)
        }
    }

    @Test func computeSnapshotDeltasAndWraparoundGuards() {
        let prev = SystemResourceSampler.RawCounters(
            physicalFootprintBytes: 50_000_000,
            peakFootprintBytes: 60_000_000,
            residentBytes: 40_000_000,
            compressedBytes: 0,
            cpuTimeNs: 1_000_000_000,
            energyNanojoules: 2_000_000_000,
            interruptWakeups: 100,
            idleWakeups: 50,
            threadCount: 8
        )
        let cur = SystemResourceSampler.RawCounters(
            physicalFootprintBytes: 55_000_000,
            peakFootprintBytes: 60_000_000,
            residentBytes: 45_000_000,
            compressedBytes: 1_000_000,
            cpuTimeNs: 1_500_000_000, // +0.5 s CPU in 1.0 s wall = 50%
            energyNanojoules: 3_000_000_000, // +1.0 J in 1.0 s = 1.0 W
            interruptWakeups: 125,
            idleWakeups: 70,
            threadCount: 10
        )

        let snap = SystemResourceSampler.computeSnapshot(
            previous: prev,
            current: cur,
            elapsedSeconds: 1.0,
            timestamp: Date(timeIntervalSince1970: 1000),
            systemTotalMemoryBytes: 16_000_000_000,
            activeProcessorCount: 10,
            thermalState: .nominal,
            isLowPowerModeEnabled: false,
            isOnBattery: false
        )
        #expect(abs((snap.cpuUsagePercent ?? 0) - 50.0) < 0.01)
        #expect(abs((snap.cpuNormalizedPercent ?? 0) - 5.0) < 0.01)
        #expect(abs((snap.energyPowerWatts ?? 0) - 1.0) < 0.01)
        #expect(abs((snap.cumulativeEnergyJoules ?? 0) - 3.0) < 0.01)
        #expect(abs((snap.interruptWakeupsPerSec ?? 0) - 25.0) < 0.01)
        #expect(abs((snap.idleWakeupsPerSec ?? 0) - 20.0) < 0.01)
        #expect(snap.energyImpact == .high)

        // Wraparound / decreasing counters yield nil instead of underflowing.
        let decreased = SystemResourceSampler.computeSnapshot(
            previous: cur,
            current: prev,
            elapsedSeconds: 1.0,
            timestamp: Date(timeIntervalSince1970: 1001),
            systemTotalMemoryBytes: 16_000_000_000,
            activeProcessorCount: 10,
            thermalState: .nominal,
            isLowPowerModeEnabled: false,
            isOnBattery: false
        )
        #expect(decreased.cpuUsagePercent == nil)
        #expect(decreased.energyPowerWatts == nil)
        #expect(decreased.interruptWakeupsPerSec == nil)
        #expect(decreased.idleWakeupsPerSec == nil)
        #expect(decreased.energyImpact == .low)
    }

    @Test func energyImpactClassificationThresholds() {
        #expect(SystemResourceSampler.classifyEnergyImpact(
            cpuUsagePercent: 5, idleWakeupsPerSec: 10, energyPowerWatts: 0.1, thermalState: .nominal
        ) == .low)
        #expect(SystemResourceSampler.classifyEnergyImpact(
            cpuUsagePercent: 25, idleWakeupsPerSec: 10, energyPowerWatts: 0.2, thermalState: .nominal
        ) == .moderate)
        #expect(SystemResourceSampler.classifyEnergyImpact(
            cpuUsagePercent: 50, idleWakeupsPerSec: 10, energyPowerWatts: 2.0, thermalState: .nominal
        ) == .high)
        #expect(SystemResourceSampler.classifyEnergyImpact(
            cpuUsagePercent: 5, idleWakeupsPerSec: 10, energyPowerWatts: nil, thermalState: .critical
        ) == .veryHigh)
    }
}
