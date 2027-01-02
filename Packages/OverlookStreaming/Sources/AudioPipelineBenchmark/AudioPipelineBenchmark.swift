#if os(macOS)
import Foundation
import OverlookDevice

@main
struct AudioPipelineBenchmark {
    static func main() async {
        do {
            let args = try parseArguments(Array(CommandLine.arguments.dropFirst()))
            if args.showHelp {
                printUsage()
                return
            }

            var offlineReport: OfflineBenchmarkReport?
            var liveReportA: LiveKVMBenchmarkReport?
            var liveReportB: LiveKVMBenchmarkReport?

            if args.offline {
                let report = await runOfflineBenchmark(loopbackDurationSec: args.loopbackDurationSec)
                offlineReport = report
                printOfflineReport(report)
            }

            if args.shouldRunLive {
                let resolved = try await CredentialResolver.resolve(cli: args.credentials)
                let featureFlags = AudioFeatureFlags(
                    micNoiseCancellation: true,
                    codeVADActivityMonitor: args.expVAD || args.expVADGate,
                    codeVADSilenceGate: args.expVADGate
                )
                if args.ab {
                    let armA = try await LiveKVMBenchmarkRunner.run(
                        host: resolved.host,
                        port: resolved.port,
                        token: resolved.token,
                        password: resolved.password,
                        totp: resolved.totp,
                        trials: args.trials,
                        steadyDurationSec: args.durationSec,
                        useCustomAudioDeviceForSystemDefault: false,
                        micNoiseCancellationMode: args.micNoiseCancellationMode,
                        featureFlags: featureFlags
                    )
                    liveReportA = armA
                    printLiveReport(armA)

                    try? await Task.sleep(nanoseconds: 1_000_000_000)

                    let armB = try await LiveKVMBenchmarkRunner.run(
                        host: resolved.host,
                        port: resolved.port,
                        token: resolved.token,
                        password: resolved.password,
                        totp: resolved.totp,
                        trials: args.trials,
                        steadyDurationSec: args.durationSec,
                        useCustomAudioDeviceForSystemDefault: true,
                        micNoiseCancellationMode: args.micNoiseCancellationMode,
                        featureFlags: featureFlags
                    )
                    liveReportB = armB
                    printLiveReport(armB)

                    printABComparison(armA: armA, armB: armB)
                } else {
                    let report = try await LiveKVMBenchmarkRunner.run(
                        host: resolved.host,
                        port: resolved.port,
                        token: resolved.token,
                        password: resolved.password,
                        totp: resolved.totp,
                        trials: args.trials,
                        steadyDurationSec: args.durationSec,
                        useCustomAudioDeviceForSystemDefault: args.customADM,
                        micNoiseCancellationMode: args.micNoiseCancellationMode,
                        featureFlags: featureFlags
                    )
                    if args.customADM {
                        liveReportB = report
                    } else {
                        liveReportA = report
                    }
                    printLiveReport(report)
                }
            }

            if let jsonPath = args.jsonPath {
                let output = AudioBenchmarkOutput(
                    offline: offlineReport,
                    liveKVM: liveReportA,
                    liveKVMCustomADM: liveReportB
                )
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(output)
                let url = URL(fileURLWithPath: jsonPath)
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try data.write(to: url)
                print("\nWrote JSON report to \(url.path)")
            }
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private struct CLIArgs {
        var showHelp = false
        var offline = false
        var shouldRunLive = false
        var customADM = false
        var ab = false
        var micNoiseCancellationMode: MicrophoneNoiseCancellationMode = .off
        var expVAD = false
        var expVADGate = false
        var trials = 5
        var durationSec = 10.0
        var loopbackDurationSec = 2.5
        var jsonPath: String?
        var credentials = BenchCredentialsConfig()
    }

    private static func parseArguments(_ raw: [String]) throws -> CLIArgs {
        var args = CLIArgs()
        var i = 0
        while i < raw.count {
            let arg = raw[i]
            switch arg {
            case "-h", "--help":
                args.showHelp = true
            case "--offline":
                args.offline = true
            case "--custom-adm":
                args.customADM = true
            case "--ab":
                args.ab = true
            case "--exp-vad":
                args.expVAD = true
            case "--exp-vad-gate":
                args.expVADGate = true
            case "--mic-nc":
                i += 1
                guard i < raw.count,
                      let mode = MicrophoneNoiseCancellationMode(rawValue: raw[i]) else {
                    let valid = MicrophoneNoiseCancellationMode.allCases.map(\.rawValue).joined(separator: "|")
                    throw ArgumentError("Invalid value for --mic-nc (expected \(valid))")
                }
                args.micNoiseCancellationMode = mode
            case "--host":
                i += 1
                guard i < raw.count else { throw ArgumentError("Missing value for --host") }
                args.credentials.host = raw[i]
                args.shouldRunLive = true
            case "--port":
                i += 1
                guard i < raw.count, let port = Int(raw[i]), (1...65535).contains(port) else {
                    throw ArgumentError("Invalid value for --port")
                }
                args.credentials.port = port
            case "--trials":
                i += 1
                guard i < raw.count, let n = Int(raw[i]), n > 0 else {
                    throw ArgumentError("Invalid value for --trials")
                }
                args.trials = n
            case "--duration":
                i += 1
                guard i < raw.count, let d = Double(raw[i]), d > 0 else {
                    throw ArgumentError("Invalid value for --duration")
                }
                args.durationSec = d
            case "--loopback-duration":
                i += 1
                guard i < raw.count, let d = Double(raw[i]), d > 0 else {
                    throw ArgumentError("Invalid value for --loopback-duration")
                }
                args.loopbackDurationSec = d
            case "--token":
                i += 1
                guard i < raw.count else { throw ArgumentError("Missing value for --token") }
                args.credentials.token = raw[i]
                args.shouldRunLive = true
            case "--password":
                i += 1
                guard i < raw.count else { throw ArgumentError("Missing value for --password") }
                args.credentials.password = raw[i]
                args.shouldRunLive = true
            case "--totp":
                i += 1
                guard i < raw.count else { throw ArgumentError("Missing value for --totp") }
                args.credentials.totp = raw[i]
            case "--json":
                i += 1
                guard i < raw.count else { throw ArgumentError("Missing value for --json") }
                args.jsonPath = raw[i]
            default:
                throw ArgumentError("Unknown argument: \(arg)")
            }
            i += 1
        }

        if !args.showHelp && !args.offline && !args.shouldRunLive {
            if let envHost = ProcessInfo.processInfo.environment["OVERLOOK_BENCH_HOST"], !envHost.isEmpty {
                args.shouldRunLive = true
            } else if let fileHost = CredentialResolver.loadLocalDotEnv()["OVERLOOK_BENCH_HOST"], !fileHost.isEmpty {
                args.shouldRunLive = true
            } else {
                args.offline = true
            }
        }
        return args
    }

    private struct ArgumentError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private static func printUsage() {
        print("""
        Usage: AudioPipelineBenchmark [OPTIONS]

        Modes:
          --offline                  Run CoreAudio HAL latency/jitter + local WebRTC loopback benchmark
          --host <host>              Run authenticated live KVM 5-step audio/mic benchmark
          --custom-adm               Use WebRTCAudioDevice for System Default (Arm B)
          --ab                       Run Arm A (stock AudioDeviceMac) then Arm B (WebRTCAudioDevice)
          --mic-nc <mode>            Mic noise cancellation: off|webrtcNS|voiceIsolation
          --exp-vad                  Enable experimental code-vad speech activity monitor
          --exp-vad-gate             Enable experimental code-vad zero-delay soft silence gate (implies --exp-vad)

        Live KVM Options:
          --port <port>              KVM HTTPS/WSS port (default: 443 or OVERLOOK_BENCH_PORT)
          --trials <n>               Number of trials (default: 5)
          --duration <sec>           Steady-state sample window in seconds (default: 10)
          --token <tok>              GLKVM auth_token (default: env/.env/Keychain)
          --password <pw>            GLKVM password (default: env/.env/Keychain)
          --totp <code>              Optional 2FA TOTP code (default: OVERLOOK_BENCH_2FA)

        Output Options:
          --json <path>              Write machine-readable JSON report to <path>
          -h, --help                 Show this help message
        """)
    }

    private static func runOfflineBenchmark(loopbackDurationSec: Double) async -> OfflineBenchmarkReport {
        let devices = CoreAudioHALProbe.enumerateDeviceLatencies()
        let inUnit = CoreAudioHALProbe.probeAudioUnitJitter(isInput: true, requestedBufferFrames: nil)
        let outUnit = CoreAudioHALProbe.probeAudioUnitJitter(isInput: false, requestedBufferFrames: nil)
        let lowInUnit = CoreAudioHALProbe.probeAudioUnitJitter(isInput: true, requestedBufferFrames: 256)
        let lowOutUnit = CoreAudioHALProbe.probeAudioUnitJitter(isInput: false, requestedBufferFrames: 256)
        let loopback = await WebRTCLoopbackProbe.run(durationSeconds: loopbackDurationSec)

        var sysInfo = utsname()
        uname(&sysInfo)
        let arch = withUnsafePointer(to: &sysInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) {
                String(cString: $0)
            }
        }

        return OfflineBenchmarkReport(
            timestampISO8601: ISO8601DateFormatter().string(from: Date()),
            hostArchitecture: arch,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            halDevices: devices,
            defaultInputUnitProbe: inUnit,
            defaultOutputUnitProbe: outUnit,
            lowLatencyInputUnitProbe: lowInUnit,
            lowLatencyOutputUnitProbe: lowOutUnit,
            webrtcLoopback: loopback
        )
    }

    private static func printOfflineReport(_ r: OfflineBenchmarkReport) {
        print("=== AudioPipelineBenchmark (Offline) ===")
        print("Timestamp: \(r.timestampISO8601) | Arch: \(r.hostArchitecture) | OS: \(r.osVersion)")
        print("\n[Directly Measured CoreAudio HAL Latency Components]")
        if r.halDevices.isEmpty {
            print("  No active CoreAudio input/output devices found.")
        } else {
            print("  Scope   Def  Transport    SR(Hz)  Ch  DevFr  StrFr  SafeFr  BufFr(Min-Max)      AU(ms)  TotalHAL(ms)  CoreAudioDevices(ms)  Name")
            for d in r.halDevices {
                let defMark = d.isDefault ? "*" : " "
                let btMark = d.isBluetooth ? "\(d.transportType)(BT)" : d.transportType
                let auStr = d.audioUnitLatencyMs.map { String(format: "%.2f", $0) } ?? "n/a"
                let modelStr = d.coreAudioDevicesModelLatencyMs.map { String(format: "%.2f", $0) } ?? "n/a"
                let line = String(
                    format: "  %-6s  %s    %-11s  %6.0f  %2d  %5u  %5u  %6u  %5u(%u-%u)  %6s  %12.2f  %20s  %s",
                    (d.scope as NSString).utf8String!,
                    (defMark as NSString).utf8String!,
                    (btMark as NSString).utf8String!,
                    d.sampleRateHz,
                    d.channelCount,
                    d.deviceLatencyFrames,
                    d.streamLatencyFrames,
                    d.safetyOffsetFrames,
                    d.bufferFrameSizeFrames,
                    d.minBufferFrameSizeFrames,
                    d.maxBufferFrameSizeFrames,
                    (auStr as NSString).utf8String!,
                    d.directlyMeasuredHalLatencyMs,
                    (modelStr as NSString).utf8String!,
                    (d.name as NSString).utf8String!
                )
                print(line)
            }
        }

        print("\n[Directly Measured AUHAL Start/Stop & Callback Timing Jitter (Default vs 256-fr Target)]")
        for (label, probe) in [
            ("default-in", r.defaultInputUnitProbe),
            ("default-out", r.defaultOutputUnitProbe),
            ("lowlat-in(256)", r.lowLatencyInputUnitProbe),
            ("lowlat-out(256)", r.lowLatencyOutputUnitProbe),
        ] {
            if probe.available {
                print(String(
                    format: "  %-15s (%s): buf=%u fr, start=%.2f ms, stop=%.2f ms, n=%d, nom=%.2f ms, p50=%.2f ms, p95=%.2f ms, max=%.2f ms (p95_jit=%.2f ms, max_jit=%.2f ms)",
                    (label as NSString).utf8String!,
                    ((probe.deviceName ?? "Unknown") as NSString).utf8String!,
                    probe.bufferFrameSizeFrames ?? 0,
                    probe.startDurationMs ?? 0,
                    probe.stopDurationMs ?? 0,
                    probe.callbackCount,
                    probe.nominalCallbackPeriodMs ?? 0,
                    probe.p50DeltaMs ?? 0,
                    probe.p95DeltaMs ?? 0,
                    probe.maxDeltaMs ?? 0,
                    probe.p95JitterMs ?? 0,
                    probe.maxJitterMs ?? 0
                ))
            } else {
                print("  \(label): unavailable (\(probe.errorMessage ?? "unknown"))")
            }
        }

        print("\n[Directly Measured Local WebRTC Opus Loopback]")
        let lb = r.webrtcLoopback
        if lb.available {
            if let note = lb.skippedReason { print("  Note: \(note)") }
            let fmtOpt: (Double?, String) -> String = { val, f in val.map { String(format: f, $0) } ?? "n/a" }
            let fmtInt: (Int?) -> String = { val in val.map(String.init) ?? "n/a" }
            print(
                "  setup=\(fmtOpt(lb.setupMs, "%.2f")) ms, samples=\(lb.sampleCount), " +
                "in=\(fmtOpt(lb.inboundKbpsAvg, "%.1f")) kbps, out=\(fmtOpt(lb.outboundKbpsAvg, "%.1f")) kbps, " +
                "playout=\(fmtOpt(lb.inboundPlayoutDelayMsAvg, "%.1f")) ms, jitter=\(fmtOpt(lb.inboundJitterMsAvg, "%.2f")) ms, " +
                "iceRTT=\(fmtOpt(lb.iceRttMsAvg, "%.2f")) ms, remInboundRTT=\(fmtOpt(lb.remoteInboundRttMsAvg, "%.2f")) ms, " +
                "inLost=\(fmtInt(lb.inboundPacketsLostMax)), remLost=\(fmtInt(lb.remoteInboundPacketsLostMax)), " +
                "concealedDelta=\(fmtInt(lb.inboundConcealedSamplesDelta)), outPktsDelta=\(fmtInt(lb.outboundPacketsSentDelta))"
            )
        } else {
            print("  Unavailable: \(lb.skippedReason ?? lb.errorMessage ?? "unknown")")
        }
    }

    private static func printLiveReport(_ r: LiveKVMBenchmarkReport) {
        print("\n=== AudioPipelineBenchmark (Live KVM: \(r.host):\(r.port)) ===")
        print("Timestamp: \(r.timestampISO8601) | video_mode=\(r.videoMode) | ADM=\(r.admLabel) | micNC=\(r.micNoiseCancellationMode) | expVAD=\(r.codeVADActivityMonitor) | expVADGate=\(r.codeVADSilenceGate) | trials=\(r.trialsRequested) | duration=\(r.steadyStateDurationSec)s")

        if let sdp = r.opusSdpCheck {
            print("\n[Live Janus Opus SDP Negotiation Verification]")
            print("  Janus accepted tuned answer: \(sdp.janusAccepted)")
            print("  Flags: minptime=10=\(sdp.hasMinptime10), useinbandfec=1=\(sdp.hasUseInbandFec1), usedtx=0=\(sdp.hasUsedtx0), stereo=1=\(sdp.hasStereo1), sprop-stereo=0=\(sdp.hasSpropStereo0)")
            for line in sdp.offerOpusLines { print("  Offer:        \(line)") }
            for line in sdp.rawAnswerOpusLines { print("  RawAnswer:    \(line)") }
            for line in sdp.tunedAnswerOpusLines { print("  TunedAnswer:  \(line)") }
        }

        if !r.activeCoreAudioDevicesDuringMic.isEmpty {
            print("\n[CoreAudio Devices Observed While mic=true Active]")
            for d in r.activeCoreAudioDevicesDuringMic {
                print(String(
                    format: "  %-6s  %-11s  %6.0f Hz  %dch  buf=%4u fr  HAL=%.2f ms  %s",
                    (d.scope as NSString).utf8String!,
                    (d.transportType as NSString).utf8String!,
                    d.sampleRateHz,
                    d.channelCount,
                    d.bufferFrameSizeFrames,
                    d.directlyMeasuredHalLatencyMs,
                    (d.name as NSString).utf8String!
                ))
            }
        }

        let fmtOpt: (Double?, String) -> String = { val, f in val.map { String(format: f, $0) } ?? "n/a" }
        let fmtInt: (Int?) -> String = { val in val.map(String.init) ?? "n/a" }

        print("\n[Directly Measured Component Metrics & WebRTCManager audioTelemetry]")
        for t in r.trials {
            print("  Trial \(t.trialIndex):")
            print(
                "    ColdConnect: sigCreateAttach=\(fmtOpt(t.coldConnect.signalingCreateAttachMs, "%.1f")) ms, " +
                "videoICE=\(fmtOpt(t.coldConnect.videoIceConnectMs, "%.1f")) ms, " +
                "audioICE=\(fmtOpt(t.coldConnect.audioPlaybackIceConnectMs, "%.1f")) ms, " +
                "firstAudioRTP=\(fmtOpt(t.coldConnect.firstAudioRtpPacketMs, "%.1f")) ms, " +
                "mgrAudioSetup=\(fmtOpt(t.coldConnect.webRTCManagerAudioSetupMs, "%.1f")) ms"
            )
            print(
                "    PlaybackSteady: ice=\(t.playbackSteady.telemetry?.audioIceState ?? "n/a"), " +
                "in=\(fmtOpt(t.playbackSteady.inboundAudioKbpsAvg, "%.1f")) kbps, " +
                "playout=\(fmtOpt(t.playbackSteady.inboundAudioPlayoutDelayMsAvg, "%.1f")) ms " +
                "(target=\(fmtOpt(t.playbackSteady.inboundAudioTargetDelayMsAvg, "%.1f")) ms), " +
                "jitter=\(fmtOpt(t.playbackSteady.inboundAudioJitterMsAvg, "%.2f")) ms, " +
                "lost=\(fmtInt(t.playbackSteady.inboundAudioPacketsLostMax)), " +
                "concealed=\(fmtInt(t.playbackSteady.concealedSamplesDelta)), " +
                "audioIceRTT=\(fmtOpt(t.playbackSteady.audioIceRttMsAvg, "%.1f")) ms, " +
                "outHAL=\(fmtOpt(t.playbackSteady.outLatencyMs, "%.2f")) ms"
            )
            print(
                "    MicTransition: setup=\(fmtOpt(t.micTransition.micToggleSetupMs, "%.1f")) ms, " +
                "micEnabled=\(t.micTransition.micEnabledObserved), " +
                "videoStall=\(t.micTransition.videoFramesDroppedOrStalled ? "YES" : "no")"
            )
            print(
                "    DuplexSteady: ice=\(t.duplexSteady.telemetry?.audioIceState ?? "n/a"), " +
                "SR=\(fmtOpt(t.duplexSteady.telemetry?.sampleRateHz, "%.0f")) Hz, " +
                "ioBuf=\(fmtOpt(t.duplexSteady.telemetry?.ioBufferDurationMs, "%.2f")) ms, " +
                "out=\(fmtOpt(t.duplexSteady.outboundAudioKbpsAvg, "%.1f")) kbps, " +
                "outPktsDelta=\(fmtInt(t.duplexSteady.outboundAudioPacketsSentDelta)), " +
                "remRTT=\(fmtOpt(t.duplexSteady.remoteInboundRttMsAvg, "%.1f")) ms, " +
                "remJitter=\(fmtOpt(t.duplexSteady.remoteInboundJitterMsAvg, "%.2f")) ms, " +
                "remLost=\(fmtInt(t.duplexSteady.remoteInboundPacketsLostMax)), " +
                "playout=\(fmtOpt(t.duplexSteady.inboundAudioPlayoutDelayMsAvg, "%.1f")) ms, " +
                "iceRTT=\(fmtOpt(t.duplexSteady.audioIceRttMsAvg, "%.1f")) ms, " +
                "concealed=\(fmtInt(t.duplexSteady.concealedSamplesDelta)), " +
                "inHAL=\(fmtOpt(t.duplexSteady.inLatencyMs, "%.2f")) ms, " +
                "outHAL=\(fmtOpt(t.duplexSteady.outLatencyMs, "%.2f")) ms" +
                (t.duplexSteady.telemetry?.speechProbability.map {
                    String(format: ", vadProb=%.2f, vadSpeech=%@", $0, (t.duplexSteady.telemetry?.isSpeechDetected == true ? "true" : "false"))
                } ?? "")
            )
            print(String(
                format: "    RapidToggle(10x): success=%.0f%% (%d/%d), p50=%@ ms, p95=%@ ms, max=%@ ms, hung=%d",
                t.rapidToggle.connectSuccessRate * 100.0,
                t.rapidToggle.cyclesSucceeded,
                t.rapidToggle.cyclesAttempted,
                fmtOpt(t.rapidToggle.p50RecoveryMs, "%.1f"),
                fmtOpt(t.rapidToggle.p95RecoveryMs, "%.1f"),
                fmtOpt(t.rapidToggle.maxRecoveryMs, "%.1f"),
                t.rapidToggle.hungHandlesObserved
            ))
        }

        print("\n[Derived End-to-End Estimates (Component Sums — Not Hardware Loopback Impulse)]")
        for t in r.trials {
            let pbEst = t.playbackSteady.estimatedKvmToEarMs.map { String(format: "%.1f ms", $0) } ?? "n/a"
            let dupEar = t.duplexSteady.estimatedKvmToEarMs.map { String(format: "%.1f ms", $0) } ?? "n/a"
            let dupMic = t.duplexSteady.estimatedMicToKvmTransportMs.map { String(format: "%.1f ms", $0) } ?? "n/a"
            print("  Trial \(t.trialIndex): estKvmToEar(playback)=\(pbEst) | estKvmToEar(duplex)=\(dupEar) | estMicToKvmTransport=\(dupMic)")
        }
    }

    private static func printABComparison(armA: LiveKVMBenchmarkReport, armB: LiveKVMBenchmarkReport) {
        let fmt: (Double?) -> String = { $0.map { String(format: "%.2f", $0) } ?? "n/a" }
        print("\n=== A/B Summary (Medians across \(armA.trials.count) trials) ===")
        print("  Metric                                      | Arm A (AudioDeviceMac) | Arm B (WebRTCAudioDevice)")
        print("  --------------------------------------------+------------------------+--------------------------")
        let rows: [(String, Double?, Double?)] = [
            ("WebRTCManager audio setup (ms)",
             BenchmarkMath.median(armA.trials.compactMap(\.coldConnect.webRTCManagerAudioSetupMs)),
             BenchmarkMath.median(armB.trials.compactMap(\.coldConnect.webRTCManagerAudioSetupMs))),
            ("Playback playout delay (ms)",
             BenchmarkMath.median(armA.trials.compactMap(\.playbackSteady.inboundAudioPlayoutDelayMsAvg)),
             BenchmarkMath.median(armB.trials.compactMap(\.playbackSteady.inboundAudioPlayoutDelayMsAvg))),
            ("Playback audio ICE RTT (ms)",
             BenchmarkMath.median(armA.trials.compactMap(\.playbackSteady.audioIceRttMsAvg)),
             BenchmarkMath.median(armB.trials.compactMap(\.playbackSteady.audioIceRttMsAvg))),
            ("Mic toggle setup (ms)",
             BenchmarkMath.median(armA.trials.compactMap(\.micTransition.micToggleSetupMs)),
             BenchmarkMath.median(armB.trials.compactMap(\.micTransition.micToggleSetupMs))),
            ("Duplex IO buffer (ms)",
             BenchmarkMath.median(armA.trials.compactMap { $0.duplexSteady.telemetry?.ioBufferDurationMs }),
             BenchmarkMath.median(armB.trials.compactMap { $0.duplexSteady.telemetry?.ioBufferDurationMs })),
            ("Duplex Input HAL latency (ms)",
             BenchmarkMath.median(armA.trials.compactMap(\.duplexSteady.inLatencyMs)),
             BenchmarkMath.median(armB.trials.compactMap(\.duplexSteady.inLatencyMs))),
            ("Duplex Output HAL latency (ms)",
             BenchmarkMath.median(armA.trials.compactMap(\.duplexSteady.outLatencyMs)),
             BenchmarkMath.median(armB.trials.compactMap(\.duplexSteady.outLatencyMs))),
            ("Duplex outbound bitrate (kbps)",
             BenchmarkMath.median(armA.trials.compactMap(\.duplexSteady.outboundAudioKbpsAvg)),
             BenchmarkMath.median(armB.trials.compactMap(\.duplexSteady.outboundAudioKbpsAvg))),
            ("Duplex remote-inbound RTT (ms)",
             BenchmarkMath.median(armA.trials.compactMap(\.duplexSteady.remoteInboundRttMsAvg)),
             BenchmarkMath.median(armB.trials.compactMap(\.duplexSteady.remoteInboundRttMsAvg))),
            ("Duplex remote-inbound jitter (ms)",
             BenchmarkMath.median(armA.trials.compactMap(\.duplexSteady.remoteInboundJitterMsAvg)),
             BenchmarkMath.median(armB.trials.compactMap(\.duplexSteady.remoteInboundJitterMsAvg))),
            ("Duplex playout delay (ms)",
             BenchmarkMath.median(armA.trials.compactMap(\.duplexSteady.inboundAudioPlayoutDelayMsAvg)),
             BenchmarkMath.median(armB.trials.compactMap(\.duplexSteady.inboundAudioPlayoutDelayMsAvg))),
            ("Est. Mic-to-KVM transport (ms)",
             BenchmarkMath.median(armA.trials.compactMap(\.duplexSteady.estimatedMicToKvmTransportMs)),
             BenchmarkMath.median(armB.trials.compactMap(\.duplexSteady.estimatedMicToKvmTransportMs))),
            ("Est. KVM-to-Ear duplex (ms)",
             BenchmarkMath.median(armA.trials.compactMap(\.duplexSteady.estimatedKvmToEarMs)),
             BenchmarkMath.median(armB.trials.compactMap(\.duplexSteady.estimatedKvmToEarMs))),
            ("Rapid toggle p50 recovery (ms)",
             BenchmarkMath.median(armA.trials.compactMap(\.rapidToggle.p50RecoveryMs)),
             BenchmarkMath.median(armB.trials.compactMap(\.rapidToggle.p50RecoveryMs))),
            ("Rapid toggle max recovery (ms)",
             BenchmarkMath.median(armA.trials.compactMap(\.rapidToggle.maxRecoveryMs)),
             BenchmarkMath.median(armB.trials.compactMap(\.rapidToggle.maxRecoveryMs))),
        ]
        for (name, aVal, bVal) in rows {
            let line = String(
                format: "  %-42s  | %22s | %24s",
                (name as NSString).utf8String!,
                (fmt(aVal) as NSString).utf8String!,
                (fmt(bVal) as NSString).utf8String!
            )
            print(line)
        }
    }
}
#else
@main
struct AudioPipelineBenchmark {
    static func main() {}
}
#endif
