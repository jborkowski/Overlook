import Darwin
import Darwin.Mach
import Foundation

public enum SystemMetricsFeatureFlag {
    public static let storageKey = "overlook.diagnostics.systemMetricsEnabled"
}

public enum EnergyImpactLevel: String, Equatable, Sendable {
    case low
    case moderate
    case high
    case veryHigh

    public var displayName: String {
        switch self {
        case .low: "Low"
        case .moderate: "Moderate"
        case .high: "High"
        case .veryHigh: "Very High"
        }
    }
}

public struct SystemResourceSnapshot: Equatable, Sendable {
    public let timestamp: Date

    // Memory
    public let physicalFootprintBytes: UInt64
    public let peakFootprintBytes: UInt64?
    public let residentBytes: UInt64
    public let compressedBytes: UInt64
    public let systemTotalMemoryBytes: UInt64

    // CPU
    /// Process CPU usage on a per-core scale (100% = one full CPU core).
    public let cpuUsagePercent: Double?
    /// Process CPU usage normalized to total active processors (0–100%).
    public let cpuNormalizedPercent: Double?
    public let activeProcessorCount: Int
    public let threadCount: Int?

    // Energy & thermal
    public let energyPowerWatts: Double?
    public let cumulativeEnergyJoules: Double?
    public let interruptWakeupsPerSec: Double?
    public let idleWakeupsPerSec: Double?
    public let thermalState: ProcessInfo.ThermalState
    public let isLowPowerModeEnabled: Bool
    public let isOnBattery: Bool
    public let energyImpact: EnergyImpactLevel

    public var memoryFractionOfSystem: Double? {
        guard systemTotalMemoryBytes > 0 else { return nil }
        return Double(physicalFootprintBytes) / Double(systemTotalMemoryBytes)
    }
}

public struct SystemResourceSampler: Sendable {
    struct RawCounters: Equatable, Sendable {
        let physicalFootprintBytes: UInt64
        let peakFootprintBytes: UInt64?
        let residentBytes: UInt64
        let compressedBytes: UInt64
        let cpuTimeNs: UInt64?
        let energyNanojoules: UInt64?
        let interruptWakeups: UInt64?
        let idleWakeups: UInt64?
        let threadCount: Int?
    }

    private static let timebaseScale: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        guard info.denom > 0 else { return 1.0 }
        return Double(info.numer) / Double(info.denom)
    }()

    private var previousCounters: RawCounters?
    private var previousInstant: ContinuousClock.Instant?
    private let clock = ContinuousClock()

    public init() {}

    public mutating func reset() {
        previousCounters = nil
        previousInstant = nil
    }

    public mutating func sample(isOnBattery: Bool) -> SystemResourceSnapshot {
        let nowInstant = clock.now
        let current = Self.readRawCounters()
        let elapsedSeconds: Double? = previousInstant.map { prev in
            let d = prev.duration(to: nowInstant)
            return Double(d.components.seconds) + Double(d.components.attoseconds) * 1e-18
        }
        let processInfo = ProcessInfo.processInfo
        let snapshot = Self.computeSnapshot(
            previous: previousCounters,
            current: current,
            elapsedSeconds: elapsedSeconds,
            timestamp: Date(),
            systemTotalMemoryBytes: processInfo.physicalMemory,
            activeProcessorCount: max(1, processInfo.activeProcessorCount),
            thermalState: processInfo.thermalState,
            isLowPowerModeEnabled: processInfo.isLowPowerModeEnabled,
            isOnBattery: isOnBattery
        )
        previousCounters = current
        previousInstant = nowInstant
        return snapshot
    }

    static func computeSnapshot(
        previous: RawCounters?,
        current: RawCounters,
        elapsedSeconds: Double?,
        timestamp: Date,
        systemTotalMemoryBytes: UInt64,
        activeProcessorCount: Int,
        thermalState: ProcessInfo.ThermalState,
        isLowPowerModeEnabled: Bool,
        isOnBattery: Bool
    ) -> SystemResourceSnapshot {
        let cores = max(1, activeProcessorCount)
        let validDt = elapsedSeconds.flatMap { ($0.isFinite && $0 > 0) ? $0 : nil }

        var cpuUsagePercent: Double?
        if let prev = previous,
           let dt = validDt,
           let prevCPU = prev.cpuTimeNs,
           let curCPU = current.cpuTimeNs,
           curCPU >= prevCPU {
            let deltaNs = Double(curCPU - prevCPU)
            cpuUsagePercent = (deltaNs / (dt * 1e9)) * 100.0
        }
        let cpuNormalizedPercent = cpuUsagePercent.map { $0 / Double(cores) }

        var energyPowerWatts: Double?
        if let prev = previous,
           let dt = validDt,
           let prevE = prev.energyNanojoules,
           let curE = current.energyNanojoules,
           curE >= prevE {
            energyPowerWatts = (Double(curE - prevE) * 1e-9) / dt
        }
        let cumulativeEnergyJoules = current.energyNanojoules.map { Double($0) * 1e-9 }

        var interruptWakeupsPerSec: Double?
        if let prev = previous,
           let dt = validDt,
           let prevW = prev.interruptWakeups,
           let curW = current.interruptWakeups,
           curW >= prevW {
            interruptWakeupsPerSec = Double(curW - prevW) / dt
        }

        var idleWakeupsPerSec: Double?
        if let prev = previous,
           let dt = validDt,
           let prevI = prev.idleWakeups,
           let curI = current.idleWakeups,
           curI >= prevI {
            idleWakeupsPerSec = Double(curI - prevI) / dt
        }

        let impact = classifyEnergyImpact(
            cpuUsagePercent: cpuUsagePercent,
            idleWakeupsPerSec: idleWakeupsPerSec,
            energyPowerWatts: energyPowerWatts,
            thermalState: thermalState
        )

        return SystemResourceSnapshot(
            timestamp: timestamp,
            physicalFootprintBytes: current.physicalFootprintBytes,
            peakFootprintBytes: current.peakFootprintBytes,
            residentBytes: current.residentBytes,
            compressedBytes: current.compressedBytes,
            systemTotalMemoryBytes: systemTotalMemoryBytes,
            cpuUsagePercent: cpuUsagePercent,
            cpuNormalizedPercent: cpuNormalizedPercent,
            activeProcessorCount: cores,
            threadCount: current.threadCount,
            energyPowerWatts: energyPowerWatts,
            cumulativeEnergyJoules: cumulativeEnergyJoules,
            interruptWakeupsPerSec: interruptWakeupsPerSec,
            idleWakeupsPerSec: idleWakeupsPerSec,
            thermalState: thermalState,
            isLowPowerModeEnabled: isLowPowerModeEnabled,
            isOnBattery: isOnBattery,
            energyImpact: impact
        )
    }

    static func classifyEnergyImpact(
        cpuUsagePercent: Double?,
        idleWakeupsPerSec: Double?,
        energyPowerWatts: Double?,
        thermalState: ProcessInfo.ThermalState
    ) -> EnergyImpactLevel {
        var score = 0
        if let cpu = cpuUsagePercent {
            if cpu >= 100 { score += 3 }
            else if cpu >= 40 { score += 2 }
            else if cpu >= 15 { score += 1 }
        }
        if let watts = energyPowerWatts {
            if watts >= 4.0 { score += 3 }
            else if watts >= 1.5 { score += 2 }
            else if watts >= 0.4 { score += 1 }
        } else if let wakeups = idleWakeupsPerSec {
            if wakeups >= 300 { score += 2 }
            else if wakeups >= 60 { score += 1 }
        }
        switch thermalState {
        case .critical: score = max(score, 5)
        case .serious: score += 2
        case .fair: score += 1
        case .nominal: break
        @unknown default: break
        }
        switch score {
        case ..<1: return .low
        case 1...2: return .moderate
        case 3...4: return .high
        default: return .veryHigh
        }
    }

    private static func readRawCounters() -> RawCounters {
        let vm = readTaskVMInfo()
        let power = readTaskPowerOrTimes()
        let threads = readThreadCount()
        return RawCounters(
            physicalFootprintBytes: vm.footprint,
            peakFootprintBytes: vm.peakFootprint,
            residentBytes: vm.resident,
            compressedBytes: vm.compressed,
            cpuTimeNs: power.cpuTimeNs,
            energyNanojoules: power.energyNanojoules,
            interruptWakeups: power.interruptWakeups,
            idleWakeups: power.idleWakeups,
            threadCount: threads
        )
    }

    private static func readTaskVMInfo() -> (footprint: UInt64, peakFootprint: UInt64?, resident: UInt64, compressed: UInt64) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else {
            return (0, nil, 0, 0)
        }
        let peak: UInt64? = info.ledger_phys_footprint_peak > 0
            ? UInt64(info.ledger_phys_footprint_peak)
            : nil
        return (
            footprint: UInt64(info.phys_footprint),
            peakFootprint: peak,
            resident: UInt64(info.resident_size),
            compressed: UInt64(info.compressed)
        )
    }

    private static func readTaskPowerOrTimes() -> (
        cpuTimeNs: UInt64?,
        energyNanojoules: UInt64?,
        interruptWakeups: UInt64?,
        idleWakeups: UInt64?
    ) {
        var powerInfo = task_power_info_v2_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_power_info_v2_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &powerInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_POWER_INFO_V2), intPtr, &count)
            }
        }
        if kr == KERN_SUCCESS {
            let totalTicks = powerInfo.cpu_energy.total_user &+ powerInfo.cpu_energy.total_system
            let cpuNs = UInt64((Double(totalTicks) * timebaseScale).rounded())
            var energyNj: UInt64?
            #if arch(arm64) || arch(arm)
            if powerInfo.task_energy > 0 {
                energyNj = powerInfo.task_energy
            }
            #endif
            return (
                cpuTimeNs: cpuNs,
                energyNanojoules: energyNj,
                interruptWakeups: powerInfo.cpu_energy.task_interrupt_wakeups,
                idleWakeups: powerInfo.cpu_energy.task_platform_idle_wakeups
            )
        }

        // Fallback: live + terminated thread times (microseconds).
        var live = task_thread_times_info_data_t()
        var liveCount = mach_msg_type_number_t(MemoryLayout<task_thread_times_info_data_t>.size / MemoryLayout<natural_t>.size)
        let liveKr = withUnsafeMutablePointer(to: &live) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(liveCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_THREAD_TIMES_INFO), intPtr, &liveCount)
            }
        }
        guard liveKr == KERN_SUCCESS else {
            return (nil, nil, nil, nil)
        }
        var totalNs = timeValueToNs(live.user_time) &+ timeValueToNs(live.system_time)

        var basic = mach_task_basic_info_data_t()
        var basicCount = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info_data_t>.size / MemoryLayout<natural_t>.size)
        let basicKr = withUnsafeMutablePointer(to: &basic) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &basicCount)
            }
        }
        if basicKr == KERN_SUCCESS {
            totalNs &+= timeValueToNs(basic.user_time) &+ timeValueToNs(basic.system_time)
        }
        return (totalNs, nil, nil, nil)
    }

    private static func timeValueToNs(_ tv: time_value_t) -> UInt64 {
        let secs = max(0, Int64(tv.seconds))
        let micros = max(0, Int64(tv.microseconds))
        return UInt64(secs) * 1_000_000_000 &+ UInt64(micros) * 1_000
    }

    private static func readThreadCount() -> Int? {
        var threadList: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        let kr = task_threads(mach_task_self_, &threadList, &threadCount)
        guard kr == KERN_SUCCESS else { return nil }
        if let list = threadList {
            for i in 0..<Int(threadCount) {
                mach_port_deallocate(mach_task_self_, list[i])
            }
            let size = vm_size_t(Int(threadCount) * MemoryLayout<thread_t>.size)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: list), size)
        }
        return Int(threadCount)
    }
}
