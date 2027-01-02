#if os(macOS)
import CoreAudio
import Foundation
import OverlookDevice
import OverlookStreaming
@preconcurrency import WebRTC

enum LiveBenchmarkError: LocalizedError {
    case missingHost
    case missingCredentials(host: String, port: Int)
    case unsupportedVideoMode(String)
    case janusDisabled502
    case signalingFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingHost:
            return "No KVM host specified. Pass --host <host> or set OVERLOOK_BENCH_HOST."
        case .missingCredentials(let host, let port):
            return "No KVM credentials found for \(host):\(port). Provide --token / --password, set OVERLOOK_BENCH_TOKEN / OVERLOOK_BENCH_PASSWORD, configure ~/.config/overlook-bench.env, or sign in via Overlook Keychain."
        case .unsupportedVideoMode(let mode):
            return "KVM Video -> Transfer mode is '\(mode)'; WebRTC audio requires 'WebRTC' mode (Janus)."
        case .janusDisabled502:
            return "KVM /janus/ws returned HTTP 502 (WebRTC (Native) is active and Janus is stopped). Switch Video -> Transfer to 'WebRTC' in the KVM web UI."
        case .signalingFailed(let message):
            return "Janus signaling failed: \(message)"
        }
    }
}

struct BenchCredentialsConfig {
    var host: String?
    var port: Int?
    var token: String?
    var password: String?
    var totp: String?
}

enum CredentialResolver {
    static func loadEnvFile(at path: String = ("~/.config/overlook-bench.env" as NSString).expandingTildeInPath) -> [String: String] {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [:] }
        var map: [String: String] = [:]
        for rawLine in text.components(separatedBy: .newlines) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            let line = trimmed.hasPrefix("export ") ? String(trimmed.dropFirst("export ".count)).trimmingCharacters(in: .whitespaces) : trimmed
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            var val = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")), val.count >= 2 {
                val = String(val.dropFirst().dropLast())
            }
            if !key.isEmpty && !val.isEmpty {
                map[key] = val
            }
        }
        return map
    }

    static func loadLocalDotEnv() -> [String: String] {
        let cwdPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".env").path
        var merged = loadEnvFile(at: ("~/.config/overlook-bench.env" as NSString).expandingTildeInPath)
        for (k, v) in loadEnvFile(at: cwdPath) {
            merged[k] = v
        }
        return merged
    }

    static func resolve(cli: BenchCredentialsConfig) async throws -> (host: String, port: Int, token: String?, password: String?, totp: String?) {
        let env = ProcessInfo.processInfo.environment
        let fileEnv = loadLocalDotEnv()

        let host = nonEmpty(cli.host)
            ?? nonEmpty(env["OVERLOOK_BENCH_HOST"])
            ?? nonEmpty(fileEnv["OVERLOOK_BENCH_HOST"])
        guard let host else {
            throw LiveBenchmarkError.missingHost
        }

        let port = cli.port
            ?? env["OVERLOOK_BENCH_PORT"].flatMap(Int.init)
            ?? fileEnv["OVERLOOK_BENCH_PORT"].flatMap(Int.init)
            ?? 443

        var token = nonEmpty(cli.token)
            ?? nonEmpty(env["OVERLOOK_BENCH_TOKEN"])
            ?? nonEmpty(fileEnv["OVERLOOK_BENCH_TOKEN"])

        var password = nonEmpty(cli.password)
            ?? nonEmpty(env["OVERLOOK_BENCH_PASSWORD"])
            ?? nonEmpty(fileEnv["OVERLOOK_BENCH_PASSWORD"])
            ?? nonEmpty(env["KVM_PASS"])
            ?? nonEmpty(fileEnv["KVM_PASS"])

        let totp = nonEmpty(cli.totp)
            ?? nonEmpty(env["OVERLOOK_BENCH_2FA"])
            ?? nonEmpty(fileEnv["OVERLOOK_BENCH_2FA"])

        if token == nil && password == nil {
            let store = DeviceCredentialStore()
            for account in ["\(host):\(port)", "\(host.lowercased()):\(port)"] {
                if token == nil {
                    token = nonEmpty(await store.read(.authToken, account: account))
                }
                if password == nil {
                    password = nonEmpty(await store.read(.password, account: account))
                }
                if token != nil || password != nil { break }
            }
        }

        guard token != nil || password != nil else {
            throw LiveBenchmarkError.missingCredentials(host: host, port: port)
        }

        return (host, port, token, password, totp)
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

enum LiveKVMBenchmarkRunner {
    @MainActor
    static func run(
        host: String,
        port: Int,
        token: String?,
        password: String?,
        totp: String?,
        trials: Int,
        steadyDurationSec: Double,
        useCustomAudioDeviceForSystemDefault: Bool,
        micNoiseCancellationMode: MicrophoneNoiseCancellationMode = .off,
        featureFlags: AudioFeatureFlags = AudioFeatureFlags()
    ) async throws -> LiveKVMBenchmarkReport {
        RTCInitializeSSL()

        let suiteName = "Overlook.AudioBenchmark.\(UUID().uuidString)"
        guard let ephemeralDefaults = UserDefaults(suiteName: suiteName) else {
            throw LiveBenchmarkError.signalingFailed("Unable to allocate ephemeral UserDefaults suite")
        }
        defer {
            ephemeralDefaults.removePersistentDomain(forName: suiteName)
        }

        let client = try GLKVMClient(
            host: host,
            port: port,
            authToken: token,
            allowInsecureTLS: true,
            defaults: ephemeralDefaults
        )
        defer { client.invalidate() }

        let activeToken: String
        if let token {
            do {
                try await client.authCheck()
                activeToken = token
            } catch {
                if let password {
                    let loggedIn = try await client.authLogin(password: password, twoFactorCode: totp)
                    client.authToken = loggedIn
                    activeToken = loggedIn
                } else {
                    throw error
                }
            }
        } else if let password {
            let loggedIn = try await client.authLogin(password: password, twoFactorCode: totp)
            client.authToken = loggedIn
            activeToken = loggedIn
        } else {
            throw LiveBenchmarkError.missingCredentials(host: host, port: port)
        }

        if let fp = client.serverCertificateFingerprint {
            DeviceCertificatePins.setPin(fp, host: host, port: port, defaults: ephemeralDefaults)
        }

        let sysConfig = try await client.getSystemConfig()
        let videoMode = sysConfig.videoMode
        if videoMode == "direct" || videoMode == "mjpeg" {
            throw LiveBenchmarkError.unsupportedVideoMode(videoMode)
        }

        let device = KVMDevice(
            id: "bench-\(host)-\(port)",
            name: host,
            host: host,
            port: port,
            type: .glinetComet,
            authToken: activeToken,
            capabilities: [.videoStreaming, .keyboardInput, .mouseInput]
        )

        // Preflight /janus/ws (catches HTTP 502 WebRTC Native).
        try await preflightJanus(device: device, defaults: ephemeralDefaults)

        // Verify tuned Opus SDP answer negotiation on live Janus.
        let sdpProbe = DirectJanusAudioProbe(device: device, defaults: ephemeralDefaults)
        let opusSdpCheck = try? await sdpProbe.verifyTunedOpusSDP(playback: true, mic: true)
        await sdpProbe.close()
        try? await Task.sleep(nanoseconds: 150_000_000)

        let halDevices = CoreAudioHALProbe.enumerateDeviceLatencies()
        let defaultInLatencyMs = halDevices.first { $0.scope == "input" && $0.isDefault }?.directlyMeasuredHalLatencyMs
        let defaultOutLatencyMs = halDevices.first { $0.scope == "output" && $0.isDefault }?.directlyMeasuredHalLatencyMs

        var trialReports: [LiveKVMTrialReport] = []
        var micActiveDevices: [CoreAudioDeviceLatencyReport] = []
        for idx in 1...max(1, trials) {
            let (report, capturedDevices) = try await runSingleTrial(
                trialIndex: idx,
                device: device,
                ephemeralDefaults: ephemeralDefaults,
                steadyDurationSec: steadyDurationSec,
                useCustomAudioDeviceForSystemDefault: useCustomAudioDeviceForSystemDefault,
                micNoiseCancellationMode: micNoiseCancellationMode,
                featureFlags: featureFlags,
                defaultInLatencyMs: defaultInLatencyMs,
                defaultOutLatencyMs: defaultOutLatencyMs
            )
            trialReports.append(report)
            if micActiveDevices.isEmpty {
                micActiveDevices = capturedDevices
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }

        let admLabel = useCustomAudioDeviceForSystemDefault
            ? "WebRTCAudioDevice (custom lock-free AUHAL)"
            : "AudioDeviceMac (stock WebRTC ADM)"

        return LiveKVMBenchmarkReport(
            timestampISO8601: ISO8601DateFormatter().string(from: Date()),
            host: host,
            port: port,
            videoMode: videoMode,
            useCustomAudioDeviceForSystemDefault: useCustomAudioDeviceForSystemDefault,
            micNoiseCancellationMode: micNoiseCancellationMode.rawValue,
            codeVADActivityMonitor: featureFlags.codeVADActivityMonitor || featureFlags.codeVADSilenceGate,
            codeVADSilenceGate: featureFlags.codeVADSilenceGate,
            admLabel: admLabel,
            trialsRequested: max(1, trials),
            steadyStateDurationSec: steadyDurationSec,
            defaultInputLatencyMs: defaultInLatencyMs,
            defaultOutputLatencyMs: defaultOutLatencyMs,
            opusSdpCheck: opusSdpCheck,
            activeCoreAudioDevicesDuringMic: micActiveDevices,
            trials: trialReports
        )
    }

    private static func preflightJanus(device: KVMDevice, defaults: UserDefaults) async throws {
        let probe = DirectJanusAudioProbe(device: device, defaults: defaults)
        try await probe.connectAndCreateSession()
        await probe.close()
    }

    @MainActor
    private static func runSingleTrial(
        trialIndex: Int,
        device: KVMDevice,
        ephemeralDefaults: UserDefaults,
        steadyDurationSec: Double,
        useCustomAudioDeviceForSystemDefault: Bool,
        micNoiseCancellationMode: MicrophoneNoiseCancellationMode,
        featureFlags: AudioFeatureFlags,
        defaultInLatencyMs: Double?,
        defaultOutLatencyMs: Double?
    ) async throws -> (LiveKVMTrialReport, [CoreAudioDeviceLatencyReport]) {
        // Phase A: Direct Janus audio-handle probe for Cold Connect (signaling + audio ICE + first audio RTP)
        let coldAudioProbe = DirectJanusAudioProbe(device: device, defaults: ephemeralDefaults)
        let coldAudioMetrics = try await coldAudioProbe.measureAudioColdConnect(playback: true, mic: false)
        await coldAudioProbe.close()
        try? await Task.sleep(nanoseconds: 150_000_000)

        // Phase B: Production WebRTCManager (Steps 1b, 2, 3, 4, 5) — keep local playout muted (volume = 0.0).
        let rtc = WebRTCManager(
            audioDefaults: ephemeralDefaults,
            useCustomAudioDeviceForSystemDefault: useCustomAudioDeviceForSystemDefault,
            requestMicrophoneAccess: { true }
        )
        rtc.setFeatureFlags(featureFlags)
        rtc.setPlaybackVolume(0.0, for: device)
        rtc.setNoiseCancellationMode(micNoiseCancellationMode, for: device)
        await rtc.setAudio(microphone: false, enabled: true, for: device)
        await rtc.setAudio(microphone: true, enabled: false, for: device)

        let videoStartNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        try await rtc.connect(to: device)
        try await waitUntil(timeoutSeconds: 10.0) { rtc.isConnected }
        let videoIceConnectMs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- videoStartNs) / 1_000_000.0

        rtc.setStatsPollInterval(0.5)
        rtc.setStatsPollingEnabled(true)

        // Wait briefly for WebRTCManager's audioPeerConnection to establish ICE before steady-state window.
        try? await waitUntil(timeoutSeconds: 5.0) {
            rtc.audioTelemetry.audioIceState == "connected" || rtc.audioTelemetry.audioIceState == "completed"
        }

        // Step 2: Playback Steady-State (directly reading rtc.audioTelemetry)
        let sampleCount = max(2, Int((steadyDurationSec / 0.5).rounded()))
        let playbackSamples = await sampleTelemetry(rtc: rtc, count: sampleCount)
        let playbackSummary = summarizeTelemetry(playbackSamples)
        let playbackOutLatency = playbackSummary.hardwareOutputLatencyMs ?? defaultOutLatencyMs
        let estimatedKvmToEarPlayback: Double? = {
            guard let rtt = playbackSummary.iceRoundTripTimeMsAvg,
                  let playout = playbackSummary.inboundPlayoutDelayMsAvg,
                  let outMs = playbackOutLatency else { return nil }
            return (rtt / 2.0) + playout + outMs
        }()

        let playbackSteady = LiveTrialPlaybackSteady(
            sampleCount: playbackSamples.count,
            inboundAudioKbpsAvg: playbackSummary.inboundKbpsAvg,
            inboundAudioPlayoutDelayMsAvg: playbackSummary.inboundPlayoutDelayMsAvg,
            inboundAudioTargetDelayMsAvg: playbackSummary.inboundTargetDelayMsAvg,
            inboundAudioJitterMsAvg: playbackSummary.inboundJitterMsAvg,
            inboundAudioPacketsLostMax: playbackSummary.inboundPacketsLostMax,
            concealedSamplesDelta: playbackSummary.inboundConcealedSamplesDelta,
            audioIceRttMsAvg: playbackSummary.iceRoundTripTimeMsAvg,
            outLatencyMs: playbackOutLatency,
            estimatedKvmToEarMs: estimatedKvmToEarPlayback,
            telemetry: playbackSummary
        )

        // Step 3: Mic Enable Transition (verify zero video stall)
        let micToggleStartNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        var videoStalledDuringToggle = rtc.isStreamStalled || !rtc.isConnected
        await rtc.setAudio(microphone: true, enabled: true, for: device)
        let micDeadlineNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 6_000_000_000
        while (!rtc.micEnabled || (rtc.audioTelemetry.audioIceState != "connected" && rtc.audioTelemetry.audioIceState != "completed"))
                && rtc.audioNotice == nil
                && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < micDeadlineNs {
            if rtc.isStreamStalled || !rtc.isConnected {
                videoStalledDuringToggle = true
            }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        let micToggleSetupMs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- micToggleStartNs) / 1_000_000.0
        if rtc.isStreamStalled || !rtc.isConnected {
            videoStalledDuringToggle = true
        }
        let micTransition = LiveTrialMicTransition(
            micToggleSetupMs: micToggleSetupMs,
            micEnabledObserved: rtc.micEnabled,
            videoFramesDroppedOrStalled: videoStalledDuringToggle,
            audioNotice: rtc.audioNotice
        )

        // Step 4: Duplex Steady-State directly on WebRTCManager (Arm A = AudioDeviceMac vs Arm B = WebRTCAudioDevice)
        let duplexSamples = await sampleTelemetry(rtc: rtc, count: sampleCount)
        let activeAudioDevices = CoreAudioHALProbe.enumerateDeviceLatencies()
        let duplexSummary = summarizeTelemetry(duplexSamples)

        let duplexInLatency = duplexSummary.hardwareInputLatencyMs ?? defaultInLatencyMs
        let duplexOutLatency = duplexSummary.hardwareOutputLatencyMs ?? defaultOutLatencyMs
        let estimatedMicToKvm: Double? = {
            guard let inMs = duplexInLatency, let remoteRtt = duplexSummary.remoteInboundRoundTripTimeMsAvg else { return nil }
            let ptimeMs = 10.0 // Opus minptime=10 negotiated in tunedAudioAnswerSDP
            return inMs + ptimeMs + (remoteRtt / 2.0)
        }()
        let estimatedKvmToEarDuplex: Double? = {
            guard let rtt = duplexSummary.iceRoundTripTimeMsAvg,
                  let playout = duplexSummary.inboundPlayoutDelayMsAvg,
                  let outMs = duplexOutLatency else { return nil }
            return (rtt / 2.0) + playout + outMs
        }()

        let duplexSteady = LiveTrialDuplexSteady(
            sampleCount: duplexSamples.count,
            outboundAudioKbpsAvg: duplexSummary.outboundKbpsAvg,
            outboundAudioPacketsSentDelta: duplexSummary.outboundPacketsSentDelta,
            totalAudioEnergyDelta: duplexSummary.outboundEnergyDelta,
            remoteInboundRttMsAvg: duplexSummary.remoteInboundRoundTripTimeMsAvg,
            remoteInboundJitterMsAvg: duplexSummary.remoteInboundJitterMsAvg,
            remoteInboundPacketsLostMax: duplexSummary.remoteInboundPacketsLostMax,
            inboundAudioPlayoutDelayMsAvg: duplexSummary.inboundPlayoutDelayMsAvg,
            inboundAudioJitterMsAvg: duplexSummary.inboundJitterMsAvg,
            audioIceRttMsAvg: duplexSummary.iceRoundTripTimeMsAvg,
            concealedSamplesDelta: duplexSummary.inboundConcealedSamplesDelta,
            inLatencyMs: duplexInLatency,
            outLatencyMs: duplexOutLatency,
            estimatedMicToKvmTransportMs: estimatedMicToKvm,
            estimatedKvmToEarMs: estimatedKvmToEarDuplex,
            telemetry: duplexSummary
        )

        // Step 5: Rapid Toggle & Reconnect Reliability (10 cycles)
        let rapidToggle = await runRapidToggleCycles(rtc: rtc, device: device, cycles: 10)
        rtc.disconnect(endingSession: true)

        let coldConnect = LiveTrialColdConnect(
            signalingCreateAttachMs: coldAudioMetrics.signalingCreateAttachMs,
            videoIceConnectMs: videoIceConnectMs,
            audioPlaybackIceConnectMs: coldAudioMetrics.audioIceConnectMs,
            firstAudioRtpPacketMs: coldAudioMetrics.firstAudioRtpMs,
            webRTCManagerAudioSetupMs: playbackSummary.setupDurationMs ?? duplexSummary.setupDurationMs
        )

        return (LiveKVMTrialReport(
            trialIndex: trialIndex,
            coldConnect: coldConnect,
            playbackSteady: playbackSteady,
            micTransition: micTransition,
            duplexSteady: duplexSteady,
            rapidToggle: rapidToggle
        ), activeAudioDevices)
    }

    @MainActor
    private static func sampleTelemetry(rtc: WebRTCManager, count: Int) async -> [AudioPipelineTelemetry] {
        var samples: [AudioPipelineTelemetry] = []
        samples.reserveCapacity(count)
        for i in 0..<count {
            if i > 0 {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            samples.append(rtc.audioTelemetry)
        }
        return samples
    }

    private static func summarizeTelemetry(_ samples: [AudioPipelineTelemetry]) -> AudioTelemetrySummary {
        let last = samples.last ?? AudioPipelineTelemetry()
        let firstConcealed = samples.compactMap(\.inboundConcealedSamples).first
        let lastConcealed = samples.compactMap(\.inboundConcealedSamples).last
        let concealedDelta = (firstConcealed != nil && lastConcealed != nil) ? max(0, lastConcealed! - firstConcealed!) : nil

        let firstPackets = samples.compactMap(\.outboundPacketsSent).first
        let lastPackets = samples.compactMap(\.outboundPacketsSent).last
        let packetsDelta = (firstPackets != nil && lastPackets != nil) ? max(0, lastPackets! - firstPackets!) : nil

        let firstEnergy = samples.compactMap(\.outboundEnergy).first
        let lastEnergy = samples.compactMap(\.outboundEnergy).last
        let energyDelta = (firstEnergy != nil && lastEnergy != nil) ? max(0.0, lastEnergy! - firstEnergy!) : nil

        return AudioTelemetrySummary(
            audioIceState: last.audioIceState,
            setupDurationMs: samples.compactMap(\.setupDurationMs).last,
            iceRoundTripTimeMsAvg: BenchmarkMath.average(samples.compactMap(\.iceRoundTripTimeMs).map(Double.init)),
            hardwareInputLatencyMs: samples.compactMap(\.hardwareInputLatencyMs).last,
            hardwareOutputLatencyMs: samples.compactMap(\.hardwareOutputLatencyMs).last,
            micProcessingLatencyMs: samples.compactMap(\.micProcessingLatencyMs).last,
            micNoiseCancellationMode: samples.compactMap(\.micNoiseCancellationMode).last,
            speechProbability: samples.compactMap(\.speechProbability).last,
            isSpeechDetected: samples.compactMap(\.isSpeechDetected).last,
            ioBufferDurationMs: samples.compactMap(\.ioBufferDurationMs).last,
            sampleRateHz: samples.compactMap(\.sampleRateHz).last,
            activeRouteSummary: samples.compactMap(\.activeRouteSummary).last,
            isBluetoothHFPActive: samples.contains(where: \.isBluetoothHFPActive),
            inboundKbpsAvg: BenchmarkMath.average(samples.compactMap(\.inboundKbps).map(Double.init)),
            inboundPlayoutDelayMsAvg: BenchmarkMath.average(samples.compactMap(\.inboundPlayoutDelayMs).map(Double.init)),
            inboundTargetDelayMsAvg: BenchmarkMath.average(samples.compactMap(\.inboundTargetDelayMs).map(Double.init)),
            inboundJitterMsAvg: BenchmarkMath.average(samples.compactMap(\.inboundJitterMs).map(Double.init)),
            inboundPacketsLostMax: samples.compactMap(\.inboundPacketsLost).max(),
            inboundConcealedSamplesDelta: concealedDelta,
            outboundKbpsAvg: BenchmarkMath.average(samples.compactMap(\.outboundKbps).map(Double.init)),
            outboundPacketsSentDelta: packetsDelta,
            outboundEnergyDelta: energyDelta,
            remoteInboundRoundTripTimeMsAvg: BenchmarkMath.average(samples.compactMap(\.remoteInboundRoundTripTimeMs).map(Double.init)),
            remoteInboundJitterMsAvg: BenchmarkMath.average(samples.compactMap(\.remoteInboundJitterMs).map(Double.init)),
            remoteInboundPacketsLostMax: samples.compactMap(\.remoteInboundPacketsLost).max()
        )
    }

    @MainActor
    private static func runRapidToggleCycles(rtc: WebRTCManager, device: KVMDevice, cycles: Int) async -> LiveTrialRapidToggle {
        var succeeded = 0
        var recoveryTimesMs: [Double] = []
        var hung = 0

        for i in 0..<cycles {
            let startNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            await rtc.setAudio(microphone: true, enabled: false, for: device)
            await rtc.setAudio(microphone: true, enabled: true, for: device)
            await rtc.setAudio(microphone: false, enabled: false, for: device)
            await rtc.setAudio(microphone: false, enabled: true, for: device)
            if i == cycles - 1 {
                await rtc.reconnect(to: device)
                rtc.setPlaybackVolume(0.0, for: device)
            }
            let deadlineNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 8_000_000_000
            while (!rtc.isConnected || !rtc.audioEnabled || !rtc.micEnabled || rtc.updatingAudio)
                    && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadlineNs {
                try? await Task.sleep(nanoseconds: 25_000_000)
            }
            let elapsedMs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- startNs) / 1_000_000.0
            if rtc.isConnected && rtc.audioEnabled && rtc.micEnabled && !rtc.updatingAudio {
                succeeded += 1
                recoveryTimesMs.append(elapsedMs)
            } else if rtc.updatingAudio {
                hung += 1
            }
        }

        return LiveTrialRapidToggle(
            cyclesAttempted: cycles,
            cyclesSucceeded: succeeded,
            connectSuccessRate: Double(succeeded) / Double(max(1, cycles)),
            p50RecoveryMs: BenchmarkMath.percentile(recoveryTimesMs, 0.50),
            p95RecoveryMs: BenchmarkMath.percentile(recoveryTimesMs, 0.95),
            maxRecoveryMs: recoveryTimesMs.max(),
            hungHandlesObserved: hung
        )
    }

    @MainActor
    private static func waitUntil(timeoutSeconds: Double, condition: () -> Bool) async throws {
        let deadlineNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + UInt64(timeoutSeconds * 1_000_000_000.0)
        while clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadlineNs {
            if condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw LiveBenchmarkError.signalingFailed("Timed out waiting for WebRTCManager connection")
    }
}

private struct ColdAudioProbeResult {
    let signalingCreateAttachMs: Double
    let audioIceConnectMs: Double
    let firstAudioRtpMs: Double?
}

private final class DirectJanusAudioProbe: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
    private let device: KVMDevice
    private let defaults: UserDefaults
    private var session: URLSession?
    private var socket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var sessionId: Int?
    private var handleId: Int?
    private var waiters: [String: CheckedContinuation<SendableJSONBox, Error>] = [:]
    private let lock = NSLock()
    private var factory: RTCPeerConnectionFactory?
    private var peerConnection: RTCPeerConnection?
    private var iceState: RTCIceConnectionState = .new
    private var pendingOfferContinuation: CheckedContinuation<String, Error>?

    init(device: KVMDevice, defaults: UserDefaults) {
        self.device = device
        self.defaults = defaults
    }

    func connectAndCreateSession() async throws {
        guard let url = URL(string: device.webRTCURL) else {
            throw LiveBenchmarkError.signalingFailed("Invalid WebRTC URL")
        }
        let delegate = DeviceTLSDelegate(host: device.host, port: device.port, defaults: defaults)
        let urlSession = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        self.session = urlSession

        var request = URLRequest(url: url)
        if !device.authToken.isEmpty {
            request.setValue("auth_token=\(device.authToken)", forHTTPHeaderField: "Cookie")
        }
        request.setValue(device.originURL, forHTTPHeaderField: "Origin")
        request.setValue("janus-protocol", forHTTPHeaderField: "Sec-WebSocket-Protocol")

        let ws = urlSession.webSocketTask(with: request)
        self.socket = ws
        ws.resume()

        receiveTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                do {
                    let msg = try await ws.receive()
                    await self.handleWSMessage(msg)
                } catch {
                    self.failWaiters(error)
                    break
                }
            }
        }

        do {
            let createResp = try await requestJanus(["janus": "create", "transaction": makeTx()])
            guard let data = createResp["data"] as? [String: Any], let sid = data["id"] as? Int else {
                throw LiveBenchmarkError.signalingFailed("Missing Janus session ID")
            }
            self.sessionId = sid
        } catch {
            if let http = ws.response as? HTTPURLResponse, http.statusCode == 502 {
                throw LiveBenchmarkError.janusDisabled502
            }
            if let mismatch = delegate.mismatch {
                throw mismatch
            }
            throw error
        }
    }

    func verifyTunedOpusSDP(playback: Bool, mic: Bool) async throws -> OpusSDPCheckReport {
        try await connectAndCreateSession()
        guard let sid = sessionId else { throw LiveBenchmarkError.signalingFailed("No session ID") }
        let attachResp = try await requestJanus([
            "janus": "attach",
            "plugin": "janus.plugin.ustreamer",
            "transaction": makeTx(),
            "session_id": sid,
        ])
        guard let attachData = attachResp["data"] as? [String: Any], let hid = attachData["id"] as? Int else {
            throw LiveBenchmarkError.signalingFailed("Missing Janus handle ID")
        }
        self.handleId = hid

        let f = RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: RTCDefaultVideoDecoderFactory())
        self.factory = f
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.iceServers = []
        guard let pc = f.peerConnection(
            with: config,
            constraints: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil),
            delegate: self
        ) else {
            throw LiveBenchmarkError.signalingFailed("Failed to allocate RTCPeerConnection")
        }
        self.peerConnection = pc
        if mic {
            let source = f.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
            let track = f.audioTrack(with: source, trackId: "sdp-check-mic0")
            _ = pc.add(track, streamIds: ["sdp-check-stream0"])
        }

        let offerSdp: String = try await withCheckedThrowingContinuation { cont in
            lock.withLock { pendingOfferContinuation = cont }
            Task {
                do {
                    try await self.sendJanus([
                        "janus": "message",
                        "transaction": self.makeTx(),
                        "session_id": sid,
                        "handle_id": hid,
                        "body": [
                            "request": "watch",
                            "params": [
                                "orientation": 0,
                                "audio": playback,
                                "video": false,
                                "mic": mic,
                                "camera": false,
                            ],
                        ],
                    ])
                } catch {
                    let c = self.lock.withLock { () -> CheckedContinuation<String, Error>? in
                        let v = self.pendingOfferContinuation
                        self.pendingOfferContinuation = nil
                        return v
                    }
                    c?.resume(throwing: error)
                }
            }
        }

        try await pc.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: offerSdp))
        let rawAnswer = try await pc.answer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        let tunedSdp = WebRTCManager.tunedAudioAnswerSDP(rawAnswer.sdp, stereoPlayback: playback, lowLatencyPtimeMs: 10)
        try await pc.setLocalDescription(RTCSessionDescription(type: rawAnswer.type, sdp: tunedSdp))
        let finalLocalSdp = pc.localDescription?.sdp ?? tunedSdp

        let startResp = try await requestJanus([
            "janus": "message",
            "body": ["request": "start"],
            "transaction": makeTx(),
            "session_id": sid,
            "handle_id": hid,
            "jsep": ["type": "answer", "sdp": finalLocalSdp],
        ])
        let janusType = startResp["janus"] as? String
        let pluginError = ((startResp["plugindata"] as? [String: Any])?["data"] as? [String: Any])?["error"]
        let janusAccepted = (janusType != "error") && (pluginError == nil)

        let tunedLines = Self.extractOpusLines(from: finalLocalSdp)
        let joinedTuned = tunedLines.joined(separator: ";")
        return OpusSDPCheckReport(
            offerOpusLines: Self.extractOpusLines(from: offerSdp),
            rawAnswerOpusLines: Self.extractOpusLines(from: rawAnswer.sdp),
            tunedAnswerOpusLines: tunedLines,
            janusAccepted: janusAccepted,
            hasMinptime10: joinedTuned.contains("minptime=10"),
            hasUseInbandFec1: joinedTuned.contains("useinbandfec=1"),
            hasUsedtx0: joinedTuned.contains("usedtx=0"),
            hasStereo1: joinedTuned.contains("stereo=\(playback ? 1 : 0)"),
            hasSpropStereo0: joinedTuned.contains("sprop-stereo=0")
        )
    }

    private static func extractOpusLines(from sdp: String) -> [String] {
        let lines = sdp.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var opusPts: [String] = []
        for line in lines where line.hasPrefix("a=rtpmap:") {
            let parts = line.dropFirst("a=rtpmap:".count).split(separator: " ", maxSplits: 1)
            if parts.count == 2 && parts[1].lowercased().hasPrefix("opus/") {
                opusPts.append(String(parts[0]))
            }
        }
        return lines.filter { line in
            opusPts.contains { pt in
                line.hasPrefix("a=rtpmap:\(pt) ") || line.hasPrefix("a=fmtp:\(pt) ")
            }
        }
    }

    func measureAudioColdConnect(playback: Bool, mic: Bool) async throws -> ColdAudioProbeResult {
        let sigStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        try await connectAndCreateSession()
        guard let sid = sessionId else { throw LiveBenchmarkError.signalingFailed("No session ID") }
        let attachResp = try await requestJanus([
            "janus": "attach",
            "plugin": "janus.plugin.ustreamer",
            "transaction": makeTx(),
            "session_id": sid,
        ])
        guard let attachData = attachResp["data"] as? [String: Any], let hid = attachData["id"] as? Int else {
            throw LiveBenchmarkError.signalingFailed("Missing Janus handle ID")
        }
        self.handleId = hid
        let signalingCreateAttachMs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- sigStart) / 1_000_000.0

        try await negotiateAudioHandle(playback: playback, mic: mic)
        let iceStart = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        try await waitForIceConnected(timeoutSeconds: 10.0)
        let audioIceConnectMs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- iceStart) / 1_000_000.0

        var firstRtpMs: Double?
        if let pc = peerConnection {
            let rtpDeadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 5_000_000_000
            while clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < rtpDeadline {
                let report = await pc.statistics()
                let hasBytes = report.statistics.values.contains { stat in
                    guard stat.type == "inbound-rtp" else { return false }
                    let kind = (stat.values["kind"] as? String) ?? (stat.values["mediaType"] as? String)
                    guard kind == "audio" || kind == nil else { return false }
                    return ((stat.values["bytesReceived"] as? NSNumber)?.int64Value ?? 0) > 0
                }
                if hasBytes {
                    firstRtpMs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- iceStart) / 1_000_000.0
                    break
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }

        return ColdAudioProbeResult(
            signalingCreateAttachMs: signalingCreateAttachMs,
            audioIceConnectMs: audioIceConnectMs,
            firstAudioRtpMs: firstRtpMs
        )
    }

    private func negotiateAudioHandle(playback: Bool, mic: Bool) async throws {
        guard let sid = sessionId, let hid = handleId else {
            throw LiveBenchmarkError.signalingFailed("Janus handle not attached")
        }

        let f = RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: RTCDefaultVideoDecoderFactory())
        self.factory = f
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.iceServers = []

        let constraints = RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: ["OfferToReceiveAudio": "true", "OfferToReceiveVideo": "false"]
        )
        guard let pc = f.peerConnection(with: config, constraints: constraints, delegate: self) else {
            throw LiveBenchmarkError.signalingFailed("Failed to allocate RTCPeerConnection")
        }
        self.peerConnection = pc

        if mic {
            let source = f.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
            let track = f.audioTrack(with: source, trackId: "bench-mic0")
            _ = pc.add(track, streamIds: ["bench-stream0"])
        }

        let offerSdp: String = try await withCheckedThrowingContinuation { cont in
            lock.withLock {
                pendingOfferContinuation = cont
            }
            Task {
                do {
                    try await self.sendJanus([
                        "janus": "message",
                        "transaction": self.makeTx(),
                        "session_id": sid,
                        "handle_id": hid,
                        "body": [
                            "request": "watch",
                            "params": [
                                "orientation": 0,
                                "audio": playback,
                                "video": false,
                                "mic": mic,
                                "camera": false,
                            ],
                        ],
                    ])
                } catch {
                    let c = self.lock.withLock { () -> CheckedContinuation<String, Error>? in
                        let v = self.pendingOfferContinuation
                        self.pendingOfferContinuation = nil
                        return v
                    }
                    c?.resume(throwing: error)
                }
            }
        }

        try await pc.setRemoteDescription(RTCSessionDescription(type: .offer, sdp: offerSdp))
        let rawAnswer = try await pc.answer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        let tunedSdp = WebRTCManager.tunedAudioAnswerSDP(rawAnswer.sdp, stereoPlayback: playback, lowLatencyPtimeMs: 10)
        try await pc.setLocalDescription(RTCSessionDescription(type: rawAnswer.type, sdp: tunedSdp))

        try await sendJanus([
            "janus": "message",
            "body": ["request": "start"],
            "transaction": makeTx(),
            "session_id": sid,
            "handle_id": hid,
            "jsep": ["type": "answer", "sdp": tunedSdp],
        ])
    }

    func close() async {
        if let sid = sessionId, let hid = handleId {
            try? await sendJanus(["janus": "detach", "transaction": makeTx(), "session_id": sid, "handle_id": hid])
        }
        if let sid = sessionId {
            try? await sendJanus(["janus": "destroy", "transaction": makeTx(), "session_id": sid])
        }
        receiveTask?.cancel()
        receiveTask = nil
        peerConnection?.close()
        peerConnection = nil
        factory = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        session?.invalidateAndCancel()
        session = nil
        failWaiters(CancellationError())
    }

    private func waitForIceConnected(timeoutSeconds: Double) async throws {
        let deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + UInt64(timeoutSeconds * 1_000_000_000.0)
        while clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadline {
            let state = lock.withLock { iceState }
            if state == .connected || state == .completed { return }
            if state == .failed || state == .closed {
                throw LiveBenchmarkError.signalingFailed("Janus audio ICE failed (\(state.rawValue))")
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        throw LiveBenchmarkError.signalingFailed("Timed out waiting for Janus audio ICE")
    }

    private func makeTx() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    private func sendJanus(_ message: [String: Any]) async throws {
        guard let data = try? JSONSerialization.data(withJSONObject: message),
              let text = String(data: data, encoding: .utf8) else {
            throw LiveBenchmarkError.signalingFailed("Failed to serialize Janus payload")
        }
        try await sendJanusText(text)
    }

    private func sendJanusText(_ text: String) async throws {
        guard let socket else {
            throw LiveBenchmarkError.signalingFailed("Socket unavailable")
        }
        try await socket.send(.string(text))
    }

    private func requestJanus(_ message: [String: Any]) async throws -> [String: Any] {
        guard let tx = message["transaction"] as? String,
              let data = try? JSONSerialization.data(withJSONObject: message),
              let text = String(data: data, encoding: .utf8) else {
            throw LiveBenchmarkError.signalingFailed("Invalid Janus request")
        }
        let boxed: SendableJSONBox = try await withCheckedThrowingContinuation { cont in
            lock.withLock { waiters[tx] = cont }
            Task {
                do {
                    try await self.sendJanusText(text)
                } catch {
                    let c = self.lock.withLock { self.waiters.removeValue(forKey: tx) }
                    c?.resume(throwing: error)
                }
            }
        }
        return boxed.value
    }

    private func failWaiters(_ error: Error) {
        let (pending, offerCont) = lock.withLock { () -> ([CheckedContinuation<SendableJSONBox, Error>], CheckedContinuation<String, Error>?) in
            let w = Array(waiters.values)
            waiters.removeAll()
            let oc = pendingOfferContinuation
            pendingOfferContinuation = nil
            return (w, oc)
        }
        for w in pending { w.resume(throwing: error) }
        offerCont?.resume(throwing: error)
    }

    private func handleWSMessage(_ msg: URLSessionWebSocketTask.Message) async {
        let data: Data?
        switch msg {
        case .string(let s): data = s.data(using: .utf8)
        case .data(let d): data = d
        @unknown default: data = nil
        }
        guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

        if let tx = json["transaction"] as? String,
           let cont = lock.withLock({ waiters.removeValue(forKey: tx) }) {
            cont.resume(returning: SendableJSONBox(value: json))
            return
        }

        let janusType = json["janus"] as? String
        if janusType == "event",
           let jsep = json["jsep"] as? [String: Any],
           (jsep["type"] as? String) == "offer",
           let sdp = jsep["sdp"] as? String {
            let cont = lock.withLock { () -> CheckedContinuation<String, Error>? in
                let c = pendingOfferContinuation
                pendingOfferContinuation = nil
                return c
            }
            cont?.resume(returning: sdp)
        } else if janusType == "trickle",
                  let cand = json["candidate"] as? [String: Any],
                  (cand["completed"] as? Bool) != true,
                  let sdp = cand["candidate"] as? String,
                  let pc = peerConnection {
            let mid = cand["sdpMid"] as? String
            let idx = (cand["sdpMLineIndex"] as? Int32) ?? Int32(cand["sdpMLineIndex"] as? Int ?? 0)
            try? await pc.add(RTCIceCandidate(sdp: sdp, sdpMLineIndex: idx, sdpMid: mid))
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCIceConnectionState) {
        lock.withLock { iceState = stateChanged }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCIceGatheringState) {
        guard stateChanged == .complete, let sid = sessionId, let hid = handleId else { return }
        Task {
            try? await self.sendJanus([
                "janus": "trickle",
                "candidate": ["completed": true],
                "transaction": self.makeTx(),
                "session_id": sid,
                "handle_id": hid,
            ])
        }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        guard let sid = sessionId, let hid = handleId else { return }
        let sdp = candidate.sdp
        let mid = candidate.sdpMid ?? "0"
        let idx = Int(candidate.sdpMLineIndex)
        Task {
            try? await self.sendJanus([
                "janus": "trickle",
                "candidate": ["candidate": sdp, "sdpMid": mid, "sdpMLineIndex": idx],
                "transaction": self.makeTx(),
                "session_id": sid,
                "handle_id": hid,
            ])
        }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams: [RTCMediaStream]) {
        if let track = rtpReceiver.track as? RTCAudioTrack {
            track.source.volume = 0.0
        }
    }
}

private struct SendableJSONBox: @unchecked Sendable {
    let value: [String: Any]
}
#endif
