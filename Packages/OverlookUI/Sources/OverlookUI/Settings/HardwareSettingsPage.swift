import SwiftUI
import OverlookFoundation
import OverlookDevice

extension WebUISettingsPanel {
    enum HardwareResetTarget: String, Identifiable {
        case hid
        case streamer
        case msd
        case inputAndVideo

        var id: String { rawValue }

        var title: String {
            switch self {
            case .hid: "Reset USB HID?"
            case .streamer: "Reset video streamer?"
            case .msd: "Reset virtual storage?"
            case .inputAndVideo: "Reset input and video?"
            }
        }

        var confirmLabel: String {
            switch self {
            case .hid: "Reset HID"
            case .streamer: "Reset Video Streamer"
            case .msd: "Reset Virtual Storage"
            case .inputAndVideo: "Reset"
            }
        }

        var message: String {
            switch self {
            case .hid: "The KVM will restart its virtual keyboard and mouse. Input may briefly stop."
            case .streamer: "The KVM will restart its video capture streamer. The picture may briefly stop."
            case .msd: "The KVM will reset its virtual storage (MSD) subsystem. Any mounted image may disconnect."
            case .inputAndVideo: "The KVM will restart its input and video services. Control and picture may briefly stop. The remote computer will stay on."
            }
        }
    }

    @ViewBuilder var hardwarePage: some View {
        if let device = kvmDeviceManager.connectedDevice {
            Section("Connected KVM & Hardware Info") {
                LabeledContent("Name", value: device.displayName).textSelection(.enabled)
                LabeledContent("Address", value: device.connectionString).textSelection(.enabled)
                if let fingerprint = DeviceCertificatePins.pin(host: device.host, port: device.port)
                    ?? kvmDeviceManager.glkvmClient?.serverCertificateFingerprint {
                    #if os(iOS) || os(visionOS)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("TLS Fingerprint")
                        Text(fingerprint).font(.footnote.monospaced()).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    #elseif os(macOS)
                    LabeledContent("TLS Fingerprint", value: DeviceCertificatePins.shortForm(fingerprint))
                        .textSelection(.enabled)
                        .help(fingerprint)
                    #endif
                }
                if let platformSummary = hardwarePlatformSummary {
                    LabeledContent("Platform / Model", value: platformSummary).textSelection(.enabled)
                }
                if let temp = deviceInfo?.socTemperatureC {
                    LabeledContent("SoC temperature", value: "\(temp.formatted(.number.precision(.fractionLength(0...1)))) °C")
                }
                if let fanSummary = hardwareFanSummary {
                    LabeledContent("Fan", value: fanSummary)
                }
                if let kvmd = deviceInfo?.kvmdVersion {
                    LabeledContent("kvmd version", value: kvmd).textSelection(.enabled)
                }
                if let streamer = deviceInfo?.streamerVersion {
                    LabeledContent("Streamer version", value: streamer).textSelection(.enabled)
                }
                if let uptime = deviceInfo?.uptimeSeconds {
                    LabeledContent("Uptime", value: formattedUptime(uptime))
                }
                HStack {
                    Spacer()
                    Button {
                        Task { await load() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .disabled(busy)
                }
            }
        }
        remoteControls {
            Section("KVM keyboard") {
                Toggle("Keyboard control", isOn: configBinding(
                    get: { $0.keyboardControl }, set: { $0.keyboardControl = $1 }, defaultValue: true
                ))
                Picker("KVM keymap", selection: configBinding(
                    get: { $0.keymap }, set: { $0.keymap = $1 }, defaultValue: "en-us"
                )) {
                    ForEach(availableKeymaps(), id: \.self) { Text($0).tag($0) }
                }
            }
            Section("USB HID Hardware") {
                if let hid = hidState {
                    let status = hidStatusDisplay(hid)
                    LabeledContent("HID status") {
                        statusBadge(status.text, tint: status.tint)
                    }
                    LabeledContent("Lock LEDs") {
                        HStack(spacing: 6) {
                            statusBadge("Caps", tint: hid.keyboard.leds.caps ? .green : .secondary)
                            statusBadge("Num", tint: hid.keyboard.leds.num ? .green : .secondary)
                            statusBadge("Scroll", tint: hid.keyboard.leds.scroll ? .green : .secondary)
                        }
                    }
                    Toggle("USB HID connected", isOn: Binding(
                        get: { hid.connected ?? hid.online },
                        set: { newValue in
                            Task {
                                await performHardwareAction(
                                    errorPrefix: "Failed to update USB HID connection",
                                    action: { try await $0.setHidConnected(newValue) },
                                    refresh: refreshHidState
                                )
                            }
                        }
                    ))
                    .disabled(busy || hid.busy)
                    hidOutputPicker("Keyboard output mode", outputs: hid.keyboard.outputs, paramKey: "keyboard_output")
                        .disabled(busy || hid.busy)
                    hidOutputPicker("Mouse output mode", outputs: hid.mouse.outputs, paramKey: "mouse_output")
                        .disabled(busy || hid.busy)
                    Toggle("Hardware mouse jiggler", isOn: Binding(
                        get: { hid.jiggler.active },
                        set: { newValue in
                            Task {
                                await performHardwareAction(
                                    errorPrefix: "Failed to update mouse jiggler",
                                    action: { try await $0.setHIDParams(["jiggler": newValue ? "true" : "false"]) },
                                    refresh: refreshHidState
                                )
                            }
                        }
                    ))
                    .disabled(busy || hid.busy || !hid.jiggler.enabled)
                    if hid.jiggler.enabled || hid.jiggler.interval != nil {
                        LabeledContent("Interval (s)") {
                            TextField("Interval (s)", value: $hidJigglerInterval, formatter: integerFormatter)
                                .labelsHidden()
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 64)
                                .multilineTextAlignment(.trailing)
                                .onSubmit { applyJigglerInterval(hidJigglerInterval) }
                            Stepper("Interval (s)", value: Binding(
                                get: { hidJigglerInterval },
                                set: { applyJigglerInterval($0) }
                            ), in: 1...3600)
                            .labelsHidden()
                        }
                        .disabled(busy || hid.busy || !hid.jiggler.enabled)
                    }
                } else {
                    Text("USB HID hardware status unavailable.")
                        .foregroundStyle(.secondary)
                }
            }
            Section("Video & Capture Hardware") {
                Picker("Video transfer mode", selection: configBinding(
                    get: { $0.videoMode },
                    set: { $0.videoMode = $1 },
                    defaultValue: ""
                )) {
                    Text("Device default").tag("")
                    if let mode = config?.videoMode, !mode.isEmpty,
                       !videoModeOptions.contains(where: { $0.0 == mode }) {
                        Text("Device value (\(mode))").tag(mode)
                    }
                    ForEach(videoModeOptions, id: \.0) { value, label in
                        Text(label).tag(value)
                    }
                }
                LabeledContent("H.264", value: capabilityLabel(streamerFeatures?.h264))
                LabeledContent("Zero delay", value: capabilityLabel(streamerFeatures?.zeroDelay))
                LabeledContent("Dynamic resolution", value: capabilityLabel(streamerFeatures?.resolution))
                LabeledContent("Quality", value: capabilityLabel(streamerFeatures?.quality))
                LabeledContent("Active resolution", value: activeResolutionText)
            }
            HardwareVirtualStorageSection(msdSummary: msdSummary, atxState: atxState)
            Section("Accessories & GPIO") {
                integerSetting("Fingerbot strength", \.fingerbotStrength, 0, 0...100)
                if let gpio = gpioState {
                    ForEach(gpio.inputs) { input in
                        let status = gpioInputStatusDisplay(input)
                        LabeledContent(input.name) {
                            statusBadge(status.text, tint: status.tint)
                        }
                    }
                    ForEach(gpio.outputs) { output in
                        LabeledContent(output.name) {
                            HStack(spacing: 10) {
                                if output.supportsPulse {
                                    Button("Pulse") {
                                        Task {
                                            await performHardwareAction(
                                                errorPrefix: "Failed to pulse \(output.name)",
                                                action: { try await $0.pulseGpio(channel: output.channel, delay: output.pulseDelay) },
                                                refresh: refreshGpioState
                                            )
                                        }
                                    }
                                    .disabled(busy || !output.online || output.busy)
                                }
                                if output.supportsSwitch {
                                    Toggle(output.name, isOn: Binding(
                                        get: { output.state ?? false },
                                        set: { newValue in
                                            Task {
                                                await performHardwareAction(
                                                    errorPrefix: "Failed to switch \(output.name)",
                                                    action: { try await $0.setGpioSwitch(channel: output.channel, state: newValue) },
                                                    refresh: refreshGpioState
                                                )
                                            }
                                        }
                                    ))
                                    .labelsHidden()
                                    .disabled(busy || !output.online || output.busy)
                                }
                            }
                        }
                    }
                }
            }
            diagnosticConfigSection
            Section {
                Button("Reset HID…") { pendingReset = .hid }.disabled(busy)
                Button("Reset Video Streamer…") { pendingReset = .streamer }.disabled(busy)
                Button("Reset Virtual Storage…") { pendingReset = .msd }.disabled(busy)
                Button("Reset Input and Video…") { pendingReset = .inputAndVideo }.disabled(busy)
            } header: {
                Text("Maintenance & Troubleshooting")
            } footer: {
                sectionFooter("Restart individual KVM subsystems if input, video, or virtual storage stops responding. The remote computer will stay on.")
            }
        }
        if !errorHistory.isEmpty {
            Section { Button("Show Error History…") { showingErrorHistory = true } }
        }
    }

    @MainActor func performReset(_ target: HardwareResetTarget) async {
        guard let client = kvmDeviceManager.glkvmClient, !isResetting else { return }
        isResetting = true
        defer { isResetting = false }
        do {
            switch target {
            case .hid:
                try await client.resetHid()
            case .streamer:
                try await client.resetStreamer()
            case .msd:
                try await client.msdReset()
            case .inputAndVideo:
                try await client.resetHid()
                try await client.resetStreamer()
            }
            await refreshHardwareAfterReset(for: client, target: target)
        } catch {
            guard client === kvmDeviceManager.glkvmClient else { return }
            recordError("Failed to \(target.confirmLabel.lowercased()): \(error)")
        }
    }

    @MainActor private func performHardwareAction(
        errorPrefix: String,
        action: (GLKVMClient) async throws -> Void,
        refresh: (GLKVMClient) async -> Void
    ) async {
        guard let client = kvmDeviceManager.glkvmClient else { return }
        isUpdatingHardware = true
        defer { isUpdatingHardware = false }
        do {
            try await action(client)
            guard client === kvmDeviceManager.glkvmClient else { return }
            await refresh(client)
        } catch {
            guard client === kvmDeviceManager.glkvmClient else { return }
            await refresh(client)
            recordError("\(errorPrefix): \(error)")
        }
    }

    @MainActor private func refreshHidState(for client: GLKVMClient) async {
        guard let refreshed = await optionalLoad({ try await client.getHidHardwareState() }),
              client === kvmDeviceManager.glkvmClient else { return }
        hidState = refreshed
        syncHidDraft(from: refreshed)
    }

    @MainActor private func refreshGpioState(for client: GLKVMClient) async {
        guard let refreshed = await optionalLoad({ try await client.getGpioState() }),
              client === kvmDeviceManager.glkvmClient else { return }
        gpioState = refreshed
    }

    @MainActor private func refreshHardwareAfterReset(for client: GLKVMClient, target: HardwareResetTarget) async {
        switch target {
        case .hid:
            await refreshHidState(for: client)
        case .streamer:
            if let st = await optionalLoad({ try await client.getStreamerState() }), client === kvmDeviceManager.glkvmClient {
                streamerState = st
                syncStreamerDraft(from: st)
            }
        case .msd:
            if let msd = await optionalLoad({ try await client.getMsdHardwareSummary() }), client === kvmDeviceManager.glkvmClient {
                msdSummary = msd
            }
        case .inputAndVideo:
            await refreshHidState(for: client)
            if let st = await optionalLoad({ try await client.getStreamerState() }), client === kvmDeviceManager.glkvmClient {
                streamerState = st
                syncStreamerDraft(from: st)
            }
        }
    }

    @MainActor func syncHidDraft(from hid: GLKVMHidState?) {
        if let interval = hid?.jiggler.interval, interval.isFinite {
            hidJigglerInterval = clamp(Int(interval.rounded()), min: 1, max: 3600)
        } else {
            hidJigglerInterval = 60
        }
    }

    @MainActor private func applyJigglerInterval(_ value: Int) {
        let clamped = clamp(value, min: 1, max: 3600)
        hidJigglerInterval = clamped
        Task {
            await performHardwareAction(
                errorPrefix: "Failed to update jiggler interval",
                action: { try await $0.setHIDParams(["jiggler_interval": String(clamped)]) },
                refresh: refreshHidState
            )
        }
    }

    @ViewBuilder
    private func hidOutputPicker(_ title: String, outputs: GLKVMHidState.Outputs, paramKey: String) -> some View {
        if !outputs.available.isEmpty {
            let active = outputs.active ?? ""
            Picker(title, selection: Binding(
                get: { active },
                set: { newValue in
                    guard !newValue.isEmpty, newValue != outputs.active else { return }
                    Task {
                        await performHardwareAction(
                            errorPrefix: "Failed to update \(title.lowercased())",
                            action: { try await $0.setHIDParams([paramKey: newValue]) },
                            refresh: refreshHidState
                        )
                    }
                }
            )) {
                if outputs.active == nil {
                    Text("Unspecified").tag("")
                } else if !active.isEmpty, !outputs.available.contains(active) {
                    Text(hidOutputLabel(active)).tag(active)
                }
                ForEach(outputs.available, id: \.self) { mode in
                    Text(hidOutputLabel(mode)).tag(mode)
                }
            }
        }
    }

    private func hidOutputLabel(_ mode: String) -> String {
        switch mode.lowercased() {
        case "usb": "USB"
        case "usb-rel", "usb_rel": "USB (Relative)"
        case "ps2": "PS/2"
        case "disabled": "Disabled"
        default: mode
        }
    }

    private func capabilityLabel(_ supported: Bool?) -> String {
        switch supported {
        case true: "Supported"
        case false: "Unsupported"
        case nil: "Unknown"
        }
    }

    private var activeResolutionText: String {
        if let size = webRTCManager.videoSize {
            return "\(Int(size.width)) × \(Int(size.height))"
        }
        if let resolution = streamerState?.params?.resolution?.trimmingCharacters(in: .whitespacesAndNewlines),
           !resolution.isEmpty {
            return resolution
        }
        return streamerState == nil ? "Unavailable" : "Automatic"
    }

    private var hardwarePlatformSummary: String? {
        guard let deviceInfo else { return nil }
        var parts: [String] = []
        for candidate in [deviceInfo.model, deviceInfo.platform, deviceInfo.hardwareType] {
            guard let candidate, !parts.contains(candidate) else { continue }
            parts.append(candidate)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var hardwareFanSummary: String? {
        guard let fan = deviceInfo?.fan else { return nil }
        var parts: [String] = []
        if let enabled = fan.enabled {
            parts.append(enabled ? "On" : "Off")
        }
        if let status = fan.status {
            parts.append(status)
        }
        if let rpm = fan.rpm {
            parts.append("\(rpm) RPM")
        }
        if let speed = fan.speedPercent {
            parts.append("\(Int(speed.rounded()))%")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func formattedUptime(_ seconds: Double) -> String {
        Duration.seconds(seconds).formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .abbreviated))
    }

    private func hidStatusDisplay(_ hid: GLKVMHidState) -> (text: String, tint: Color) {
        if hid.busy { return ("Busy", .orange) }
        if hid.online { return ("Online", .green) }
        return ("Offline", .secondary)
    }

    private func gpioInputStatusDisplay(_ input: GLKVMGpioChannel) -> (text: String, tint: Color) {
        guard input.online else { return ("Offline", .secondary) }
        switch input.state {
        case true: return ("Active", .green)
        case false: return ("Inactive", .secondary)
        case nil: return ("Unknown", .secondary)
        }
    }
}

struct HardwareVirtualStorageSection: View {
    let msdSummary: GLKVMMSDHardwareSummary?
    let atxState: ATXState?

    var showsATXPower: Bool {
        atxState?.isBoardAvailable == true
    }

    var sectionTitle: String {
        showsATXPower ? "Virtual Storage & ATX Power" : "Virtual Storage"
    }

    var body: some View {
        Section(sectionTitle) {
            if let msd = msdSummary {
                let status = msdStatusDisplay(msd)
                LabeledContent("MSD status") {
                    WebUISettingsPanel.statusBadge(status.text, tint: status.tint)
                }
                if let image = msd.image {
                    LabeledContent("Mounted image", value: image).textSelection(.enabled)
                }
                if let storage = msdStorageSummary(msd) {
                    LabeledContent("Storage", value: storage)
                }
            } else {
                LabeledContent("Virtual storage (MSD)", value: "Unavailable")
                    .foregroundStyle(.secondary)
            }
            if let atx = atxState, atx.isBoardAvailable {
                let status = atxStatusDisplay(atx)
                LabeledContent("ATX status") {
                    WebUISettingsPanel.statusBadge(status.text, tint: status.tint)
                }
                LabeledContent("Power LED", value: atxPowerLEDLabel(atx))
            }
        }
    }

    private func msdStatusDisplay(_ msd: GLKVMMSDHardwareSummary) -> (text: String, tint: Color) {
        if !msd.online { return ("Offline", .secondary) }
        if !msd.enabled { return ("Disabled", .secondary) }
        if msd.busy { return ("Busy", .orange) }
        if msd.connected == true { return ("Mounted", .green) }
        return ("Enabled", .green)
    }

    private func msdStorageSummary(_ msd: GLKVMMSDHardwareSummary) -> String? {
        let sizeText = msd.storageSize.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let freeText = msd.storageFree.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        switch (freeText, sizeText) {
        case let (free?, size?): return "\(free) free of \(size)"
        case let (nil, size?): return size
        case let (free?, nil): return "\(free) free"
        case (nil, nil): return nil
        }
    }

    private func atxStatusDisplay(_ atx: ATXState) -> (text: String, tint: Color) {
        if !atx.enabled { return ("Disabled", .secondary) }
        if atx.busy { return ("Busy", .orange) }
        return ("Enabled", .green)
    }

    private func atxPowerLEDLabel(_ atx: ATXState) -> String {
        switch atx.poweredOn {
        case true: "On"
        case false: "Off"
        case nil: "Unknown"
        }
    }
}
