import SwiftUI
import OverlookFoundation

/// Standalone diagnostics sub-screen owning its own polling state so updates never
/// invalidate the parent `WebUISettingsPanel`. Polling runs only while visible.
struct SystemMetricsSubscreen: View {
    @Environment(PowerProfile.self) private var powerProfile

    @State private var sampler = SystemResourceSampler()
    @State private var latest: SystemResourceSnapshot?
    @State private var cpuHistory: [Double] = []
    @State private var memoryHistoryMB: [Double] = []

    private static let maxHistorySamples = 30

    var body: some View {
        Group {
            if let snapshot = latest {
                memorySection(snapshot)
                cpuSection(snapshot)
                energySection(snapshot)
            } else {
                Section {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Sampling system metrics…")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                HStack {
                    Button("Sample Now") { captureSample() }
                    Spacer()
                    Button("Reset History") { resetHistory() }
                }
            } footer: {
                Text("Samples only while this screen is open (\(pollIntervalLabel)). CPU % uses a per-core scale (100% = 1 full core).")
                    .foregroundStyle(.secondary)
            }
        }
        .monospacedDigit()
        .task(id: powerProfile.isConstrained) {
            captureSample()
            while !Task.isCancelled {
                let interval = powerProfile.isConstrained ? 2.0 : 1.0
                do {
                    try await Task.sleep(for: .seconds(interval))
                } catch {
                    return
                }
                captureSample()
            }
        }
    }

    private var pollIntervalLabel: String {
        powerProfile.isConstrained ? "every 2 s in Low Power / high thermal" : "every 1 s"
    }

    @ViewBuilder private func memorySection(_ s: SystemResourceSnapshot) -> some View {
        Section("Memory") {
            LabeledContent("Physical footprint", value: formatBytes(s.physicalFootprintBytes))
            if let peak = s.peakFootprintBytes {
                LabeledContent("Peak footprint", value: formatBytes(peak))
            }
            LabeledContent("Resident (RSS)", value: formatBytes(s.residentBytes))
            if s.compressedBytes > 0 {
                LabeledContent("Compressed", value: formatBytes(s.compressedBytes))
            }
            if let fraction = s.memoryFractionOfSystem {
                LabeledContent("System RAM share", value: String(format: "%.1f%% of %@", fraction * 100.0, formatBytes(s.systemTotalMemoryBytes)))
            }
            if memoryHistoryMB.count >= 2 {
                MetricSparkBars(values: memoryHistoryMB, color: .teal, minUpperBound: 64)
                    .frame(height: 28)
                    .accessibilityLabel("Memory footprint history")
            }
        }
    }

    @ViewBuilder private func cpuSection(_ s: SystemResourceSnapshot) -> some View {
        Section("CPU") {
            LabeledContent("Process CPU", value: s.cpuUsagePercent.map { String(format: "%.1f%%", $0) } ?? "Measuring…")
            if let norm = s.cpuNormalizedPercent {
                LabeledContent("Total machine", value: String(format: "%.1f%% (%d cores)", norm, s.activeProcessorCount))
            } else {
                LabeledContent("Active cores", value: "\(s.activeProcessorCount)")
            }
            if let threads = s.threadCount {
                LabeledContent("Live threads", value: "\(threads)")
            }
            if cpuHistory.count >= 2 {
                MetricSparkBars(values: cpuHistory, color: .blue, minUpperBound: 25)
                    .frame(height: 28)
                    .accessibilityLabel("CPU usage history")
            }
        }
    }

    @ViewBuilder private func energySection(_ s: SystemResourceSnapshot) -> some View {
        Section("Energy & Thermal") {
            LabeledContent("Energy impact") {
                WebUISettingsPanel.statusBadge(s.energyImpact.displayName, tint: energyTint(s.energyImpact))
            }
            if let watts = s.energyPowerWatts {
                LabeledContent("Power draw", value: formatPower(watts))
            }
            if let joules = s.cumulativeEnergyJoules {
                LabeledContent("Cumulative energy", value: String(format: "%.2f J", joules))
            }
            if let idleW = s.idleWakeupsPerSec {
                LabeledContent("Idle wakeups", value: String(format: "%.1f / s", idleW))
            }
            if let intW = s.interruptWakeupsPerSec {
                LabeledContent("Interrupt wakeups", value: String(format: "%.1f / s", intW))
            }
            LabeledContent("Thermal state") {
                WebUISettingsPanel.statusBadge(thermalLabel(s.thermalState), tint: thermalTint(s.thermalState))
            }
            LabeledContent("Low Power Mode", value: s.isLowPowerModeEnabled ? "On" : "Off")
            LabeledContent("Power source", value: s.isOnBattery ? "Battery" : "AC / Plugged in")
        }
    }

    private func captureSample() {
        let snapshot = sampler.sample(isOnBattery: powerProfile.isOnBattery)
        latest = snapshot
        let mb = Double(snapshot.physicalFootprintBytes) / (1024.0 * 1024.0)
        memoryHistoryMB.append(mb)
        if memoryHistoryMB.count > Self.maxHistorySamples {
            memoryHistoryMB.removeFirst(memoryHistoryMB.count - Self.maxHistorySamples)
        }
        if let cpu = snapshot.cpuUsagePercent {
            cpuHistory.append(cpu)
            if cpuHistory.count > Self.maxHistorySamples {
                cpuHistory.removeFirst(cpuHistory.count - Self.maxHistorySamples)
            }
        }
    }

    private func resetHistory() {
        sampler.reset()
        cpuHistory.removeAll()
        memoryHistoryMB.removeAll()
        captureSample()
    }

    private func formatBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))), countStyle: .memory)
    }

    private func formatPower(_ watts: Double) -> String {
        if watts < 1.0 {
            return String(format: "%.0f mW", watts * 1000.0)
        }
        return String(format: "%.2f W", watts)
    }

    private func energyTint(_ level: EnergyImpactLevel) -> Color {
        switch level {
        case .low: .green
        case .moderate: .yellow
        case .high: .orange
        case .veryHigh: .red
        }
    }

    private func thermalLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "Nominal"
        case .fair: "Fair"
        case .serious: "Serious"
        case .critical: "Critical"
        @unknown default: "Unknown"
        }
    }

    private func thermalTint(_ state: ProcessInfo.ThermalState) -> Color {
        switch state {
        case .nominal: .green
        case .fair: .yellow
        case .serious: .orange
        case .critical: .red
        @unknown default: .secondary
        }
    }
}

private struct MetricSparkBars: View {
    let values: [Double]
    let color: Color
    let minUpperBound: Double

    var body: some View {
        let peak = max(minUpperBound, values.max() ?? minUpperBound)
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                let fraction = min(1.0, max(0.06, value / peak))
                RoundedRectangle(cornerRadius: 2)
                    .fill(color.opacity(0.8))
                    .frame(maxWidth: .infinity)
                    .frame(height: 28 * fraction)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }
}
