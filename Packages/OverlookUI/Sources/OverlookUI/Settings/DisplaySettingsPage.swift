import SwiftUI
import OverlookFoundation
import OverlookDevice

extension WebUISettingsPanel {
    @ViewBuilder var videoPage: some View {
        @Bindable var powerProfile = powerProfile
        Section {
            Picker("Processing", selection: configBinding(
                get: { $0.videoProcessing },
                set: { $0.videoProcessing = $1 },
                defaultValue: "low_latency_first"
            )) {
                if let mode = config?.videoProcessing, !processingOptions.contains(where: { $0.0 == mode }) {
                    Text("Device default").tag(mode)
                }
                ForEach(processingOptions, id: \.0) { value, label in Text(label).tag(value) }
            }
            Picker("Quality", selection: Binding(
                get: { selectedVideoQualityPreset },
                set: { value in
                    guard value != selectedVideoQualityPreset else { return }
                    selectedVideoQualityPreset = value
                    Task { await applyVideoQualityPreset(value) }
                }
            )) {
                Text("Low · 0.5 Mbps").tag(0)
                Text("Medium · 2 Mbps").tag(1)
                Text("High · 5 Mbps").tag(2)
                Text("Ultra · 8 Mbps").tag(3)
                Text("Maximum · 20 Mbps").tag(videoQualityInsaneTag)
                Text("Custom").tag(videoQualityCustomTag)
            }
            .disabled(busy)
        } header: {
            Text("Streaming")
        } footer: {
            sectionFooter("Low latency favors a fast response. Higher quality uses more bandwidth. Choose Custom to adjust frame rate and encoding.")
        }
        if selectedVideoQualityPreset == videoQualityCustomTag { customStream }
        Section("Display") {
            Picker("Orientation", selection: configBinding(
                get: { $0.orientation }, set: { $0.orientation = $1 }, defaultValue: 0
            )) {
                ForEach([0, 90, 180, 270], id: \.self) { Text("\($0)°").tag($0) }
            }
            Toggle("Show cursor", isOn: configBinding(
                get: { $0.showCursor }, set: { $0.showCursor = $1 }, defaultValue: true
            ))
            HStack(spacing: 12) {
                Image(systemName: "display").font(.title3).foregroundStyle(Color.accentColor)
                    .frame(width: 32, height: 32)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Display profile (EDID)").fontWeight(.medium)
                    Text(DisplayProfile.summary(for: currentEdid)).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Choose Profile…", action: openDisplayProfiles)
                    .help("Choose the display that the remote computer detects")
            }
            .disabled(busy)
        }
        Section {
            Toggle("Reduce KVM frame rate in Low Power Mode", isOn: $powerProfile.throttleKVMOnLowPower)
        } header: {
            Text("Power")
        } footer: {
            sectionFooter("Lowers KVM frame rate and bitrate during Low Power Mode or high thermal pressure and restores them automatically.")
        }
    }

    private var customStream: some View {
        Section("Custom encoding") {
            streamNumber("Frame rate (fps)", .fps, $streamerDesiredFpsText, $streamerDesiredFps,
                         (streamerLimits?.desiredFps.min ?? 1)...(streamerLimits?.desiredFps.max ?? 60))
            streamNumber("Quality", .quality, $streamerQualityText, $streamerQuality, 0...100)
                .disabled(streamerFeatures?.quality == false)
            streamNumber("Bitrate (kbps)", .bitrate, $streamerH264BitrateText, $streamerH264Bitrate,
                         (streamerLimits?.h264Bitrate.min ?? 100)...(streamerLimits?.h264Bitrate.max ?? 20000))
                .disabled(streamerFeatures?.h264 == false)
            streamNumber("Keyframe interval (GOP)", .gop, $streamerH264GopText, $streamerH264Gop,
                         (streamerLimits?.h264Gop.min ?? 1)...(streamerLimits?.h264Gop.max ?? 300))
                .disabled(streamerFeatures?.h264 == false)
            Toggle("Zero delay", isOn: Binding(get: { streamerZeroDelay }, set: {
                streamerZeroDelay = $0
                scheduleStreamerApply()
            }))
            .disabled(streamerFeatures?.zeroDelay == false)
            Picker("Resolution", selection: streamerResolutionSelection) {
                Text("Automatic").tag("")
                ForEach(["1920x1080", "1600x900", "1280x720", "1024x768"], id: \.self) { Text($0).tag($0) }
                Text("Custom").tag("custom")
            }
            .disabled(streamerFeatures?.resolution == false)
            if streamerResolutionSelection.wrappedValue == "custom" {
                TextField("Custom resolution", text: $streamerResolution, prompt: Text("1920x1080"))
                    .textFieldStyle(.roundedBorder).focused($focusedStreamerField, equals: .resolution)
                    .disabled(streamerFeatures?.resolution == false)
                    .onSubmit { focusedStreamerField = nil }
            }
        }
        .disabled(streamerState == nil)
        .onChange(of: focusedStreamerField) { old, new in
            if old != nil, old != new { commitStreamerEditsAndApplyIfNeeded() }
        }
        .onDisappear {
            if focusedStreamerField != nil { commitStreamerEditsAndApplyIfNeeded() }
        }
    }

    private func streamNumber(_ title: String, _ field: StreamerField, _ draft: Binding<String>,
                              _ number: Binding<Int>, _ range: ClosedRange<Int>) -> some View {
        LabeledContent(title) {
            TextField(title, text: draft).labelsHidden()
                .frame(width: 82).textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .focused($focusedStreamerField, equals: field)
                .onSubmit { focusedStreamerField = nil }
            Stepper(title, value: Binding(get: { number.wrappedValue }, set: {
                number.wrappedValue = $0
                draft.wrappedValue = String($0)
                scheduleStreamerApply()
            }), in: range).labelsHidden().disabled(focusedStreamerField == field)
        }
    }

    @ViewBuilder var appearancePage: some View {
        Section {
            Picker("Appearance", selection: $appAppearance) {
                ForEach(AppAppearance.allCases) { option in
                    Text(option.displayName).tag(option.rawValue)
                }
            }
            .pickerStyle(.segmented)
        } footer: {
            #if os(visionOS)
            sectionFooter("Applies to Overlook and keeps the connected KVM web interface in sync. System follows Apple Vision Pro’s current appearance.")
            #elseif os(iOS)
            sectionFooter("Applies to Overlook and keeps the connected KVM web interface in sync. System follows this iPad’s current Light or Dark appearance.")
            #elseif os(macOS)
            sectionFooter("Applies to Overlook and keeps the connected KVM web interface in sync. System follows this Mac’s current Light or Dark appearance.")
            #endif
        }
        Section {
            DisclosureGroup("Experimental") {
                Toggle("System Metrics sub-screen", isOn: $showSystemMetrics)
                if showSystemMetrics {
                    Button("Open System Metrics") {
                        search = ""
                        page = .systemMetrics
                    }
                }
            }
        }
    }

    private func applyVideoQualityPreset(_ preset: Int) async {
        guard preset != videoQualityCustomTag else { return }
        guard kvmDeviceManager.glkvmClient != nil else { return }

        var params: [String: String] = [:]
        var streamQuality: Int? = nil

        switch preset {
        case 0:
            params = ["h264_bitrate": "500", "h264_gop": "30"]
            streamQuality = 0
        case 1:
            params = ["h264_bitrate": "2000", "h264_gop": "30"]
            streamQuality = 1
        case 2:
            params = ["h264_bitrate": "5000", "h264_gop": "60"]
            streamQuality = 2
        case 3:
            params = ["h264_bitrate": "8000", "h264_gop": "60"]
            streamQuality = 3
        case videoQualityInsaneTag:
            params = ["quality": "100", "h264_bitrate": "20000", "h264_gop": "60"]
            streamQuality = 3
        default:
            return
        }

        _ = await sendStreamerParams(params, errorPrefix: "Failed to apply quality preset")
        if let streamQuality {
            updateConfig { $0.streamQuality = streamQuality }
        }
    }

    @MainActor
    private func openDisplayProfiles() {
        let manager = kvmDeviceManager
        guard !busy, let client = manager.glkvmClient else { return }
        profileEditor = DisplayProfileEditor(
            current: currentEdid, read: { try await client.getEDID() },
            write: { try await client.setEDID($0) },
            isCurrent: { manager.glkvmClient === client },
            didRead: { currentEdid = $0 }
        )
    }

    @MainActor
    func syncStreamerDraft(from state: GLKVMStreamerState?) {
        guard let params = state?.params else { return }

        if focusedStreamerField != nil { return }

        if let desiredFps = params.desiredFps { streamerDesiredFps = desiredFps }
        if let quality = params.quality { streamerQuality = quality }
        if let bitrate = params.h264Bitrate { streamerH264Bitrate = bitrate }
        if let gop = params.h264Gop { streamerH264Gop = gop }
        if let zeroDelay = params.zeroDelay { streamerZeroDelay = zeroDelay }
        streamerResolution = params.resolution ?? ""
        initialResolution = streamerResolution

        streamerDesiredFpsText = String(streamerDesiredFps)
        streamerQualityText = String(streamerQuality)
        streamerH264BitrateText = String(streamerH264Bitrate)
        streamerH264GopText = String(streamerH264Gop)
    }

    @MainActor
    private func scheduleStreamerApply() {
        let client = kvmDeviceManager.glkvmClient
        hasPendingStreamerApply = true
        applyStreamerTask?.cancel()
        applyStreamerTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, client === kvmDeviceManager.glkvmClient else { return }
            hasPendingStreamerApply = false
            await applyStreamerParams()
        }
    }

    @MainActor
    private func clampedStreamerValues(fps: Int, quality: Int, bitrate: Int, gop: Int) -> (fps: Int, quality: Int, bitrate: Int, gop: Int) {
        (
            fps: clamp(fps, min: streamerLimits?.desiredFps.min ?? 1, max: streamerLimits?.desiredFps.max ?? 60),
            quality: clamp(quality, min: 0, max: 100),
            bitrate: clamp(bitrate, min: streamerLimits?.h264Bitrate.min ?? 100, max: streamerLimits?.h264Bitrate.max ?? 20000),
            gop: clamp(gop, min: streamerLimits?.h264Gop.min ?? 1, max: streamerLimits?.h264Gop.max ?? 300)
        )
    }

    @MainActor
    private func sendStreamerParams(_ params: [String: String], errorPrefix: String) async -> Bool {
        guard let client = kvmDeviceManager.glkvmClient else { return false }
        isApplyingStreamer = true
        defer { isApplyingStreamer = false }

        do {
            try await client.setStreamerParams(params)
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled, client === kvmDeviceManager.glkvmClient else { return true }
            let st = try? await client.getStreamerState()
            guard !Task.isCancelled, client === kvmDeviceManager.glkvmClient else { return true }
            streamerState = st
            syncStreamerDraft(from: st)
            return true
        } catch {
            guard !Task.isCancelled, client === kvmDeviceManager.glkvmClient else { return false }
            recordError("\(errorPrefix): \(error)")
            return false
        }
    }

    @MainActor
    func applyStreamerParams() async {
        hasPendingStreamerApply = false
        guard streamerState != nil else { return }

        let features = streamerFeatures
        let clamped = clampedStreamerValues(
            fps: streamerDesiredFps,
            quality: streamerQuality,
            bitrate: streamerH264Bitrate,
            gop: streamerH264Gop
        )

        var params: [String: String] = ["desired_fps": String(clamped.fps)]

        if features?.quality != false {
            params["quality"] = String(clamped.quality)
        }

        if features?.h264 != false {
            params["h264_bitrate"] = String(clamped.bitrate)
            params["h264_gop"] = String(clamped.gop)
        }

        if features?.zeroDelay != false {
            params["zero_delay"] = streamerZeroDelay ? "true" : "false"
        }

        if features?.resolution != false {
            let trimmed = streamerResolution.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                params["resolution"] = trimmed
            }
        }

        _ = await sendStreamerParams(params, errorPrefix: "Failed to apply streamer params")
    }

    @MainActor
    private func commitStreamerEditsAndApplyIfNeeded() {
        let parsedFps = Int(streamerDesiredFpsText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? streamerDesiredFps
        let parsedQuality = Int(streamerQualityText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? streamerQuality
        let parsedBitrate = Int(streamerH264BitrateText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? streamerH264Bitrate
        let parsedGop = Int(streamerH264GopText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? streamerH264Gop

        let next = clampedStreamerValues(fps: parsedFps, quality: parsedQuality, bitrate: parsedBitrate, gop: parsedGop)

        let changed = next.fps != streamerDesiredFps || next.quality != streamerQuality ||
            next.bitrate != streamerH264Bitrate || next.gop != streamerH264Gop || streamerResolution != initialResolution
        streamerDesiredFps = next.fps
        streamerQuality = next.quality
        streamerH264Bitrate = next.bitrate
        streamerH264Gop = next.gop

        streamerDesiredFpsText = String(streamerDesiredFps)
        streamerQualityText = String(streamerQuality)
        streamerH264BitrateText = String(streamerH264Bitrate)
        streamerH264GopText = String(streamerH264Gop)

        if changed { scheduleStreamerApply() }
    }

    private var streamerResolutionSelection: Binding<String> {
        Binding(
            get: {
                if customResolution { return "custom" }
                let trimmed = streamerResolution.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { return "" }
                let presets: Set<String> = ["1920x1080", "1600x900", "1280x720", "1024x768"]
                if presets.contains(trimmed) {
                    return trimmed
                }
                return "custom"
            },
            set: { newValue in
                customResolution = newValue == "custom"
                if customResolution { return }
                streamerResolution = newValue
                scheduleStreamerApply()
            }
        )
    }
}
