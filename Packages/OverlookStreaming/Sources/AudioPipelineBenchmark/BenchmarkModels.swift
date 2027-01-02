#if os(macOS)
import Foundation
@preconcurrency import WebRTC

struct CoreAudioDeviceLatencyReport: Codable, Sendable {
    let deviceID: UInt32
    let uid: String
    let name: String
    let scope: String
    let isDefault: Bool
    let sampleRateHz: Double
    let channelCount: Int
    let transportType: String
    let isBluetooth: Bool
    let deviceLatencyFrames: UInt32
    let streamLatencyFrames: UInt32
    let safetyOffsetFrames: UInt32
    let bufferFrameSizeFrames: UInt32
    let minBufferFrameSizeFrames: UInt32
    let maxBufferFrameSizeFrames: UInt32
    let audioUnitLatencyMs: Double?
    let totalHardwareFrames: UInt32
    let directlyMeasuredHalLatencyMs: Double
    let coreAudioDevicesModelLatencyMs: Double?
}

struct AudioUnitJitterReport: Codable, Sendable {
    let scope: String
    let deviceName: String?
    let requestedBufferFrames: UInt32?
    let available: Bool
    let startDurationMs: Double?
    let stopDurationMs: Double?
    let sampleRateHz: Double?
    let bufferFrameSizeFrames: UInt32?
    let nominalCallbackPeriodMs: Double?
    let callbackCount: Int
    let p50DeltaMs: Double?
    let p95DeltaMs: Double?
    let maxDeltaMs: Double?
    let p95JitterMs: Double?
    let maxJitterMs: Double?
    let errorMessage: String?
}

struct WebRTCAudioStatsSnapshot: Codable, Sendable {
    let timestampEpochSec: Double
    let inboundKbps: Double?
    let inboundPlayoutDelayMs: Double?
    let inboundJitterMs: Double?
    let inboundPacketsLost: Int?
    let inboundConcealedSamples: Int?
    let outboundKbps: Double?
    let outboundPacketsSent: Int?
    let outboundAudioEnergy: Double?
    let remoteInboundRttMs: Double?
    let remoteInboundJitterMs: Double?
    let remoteInboundPacketsLost: Int?
    let iceRttMs: Double?
}

struct WebRTCLoopbackReport: Codable, Sendable {
    let available: Bool
    let skippedReason: String?
    let setupMs: Double?
    let durationSeconds: Double
    let sampleCount: Int
    let inboundKbpsAvg: Double?
    let outboundKbpsAvg: Double?
    let inboundPlayoutDelayMsAvg: Double?
    let inboundJitterMsAvg: Double?
    let inboundPacketsLostMax: Int?
    let inboundConcealedSamplesDelta: Int?
    let outboundPacketsSentDelta: Int?
    let remoteInboundRttMsAvg: Double?
    let remoteInboundJitterMsAvg: Double?
    let remoteInboundPacketsLostMax: Int?
    let iceRttMsAvg: Double?
    let errorMessage: String?
}

struct OfflineBenchmarkReport: Codable, Sendable {
    let timestampISO8601: String
    let hostArchitecture: String
    let osVersion: String
    let halDevices: [CoreAudioDeviceLatencyReport]
    let defaultInputUnitProbe: AudioUnitJitterReport
    let defaultOutputUnitProbe: AudioUnitJitterReport
    let lowLatencyInputUnitProbe: AudioUnitJitterReport
    let lowLatencyOutputUnitProbe: AudioUnitJitterReport
    let webrtcLoopback: WebRTCLoopbackReport
}

struct OpusSDPCheckReport: Codable, Sendable {
    let offerOpusLines: [String]
    let rawAnswerOpusLines: [String]
    let tunedAnswerOpusLines: [String]
    let janusAccepted: Bool
    let hasMinptime10: Bool
    let hasUseInbandFec1: Bool
    let hasUsedtx0: Bool
    let hasStereo1: Bool
    let hasSpropStereo0: Bool
}

struct AudioTelemetrySummary: Codable, Sendable {
    let audioIceState: String
    let setupDurationMs: Double?
    let iceRoundTripTimeMsAvg: Double?
    let hardwareInputLatencyMs: Double?
    let hardwareOutputLatencyMs: Double?
    let micProcessingLatencyMs: Double?
    let micNoiseCancellationMode: String?
    let speechProbability: Float?
    let isSpeechDetected: Bool?
    let ioBufferDurationMs: Double?
    let sampleRateHz: Double?
    let activeRouteSummary: String?
    let isBluetoothHFPActive: Bool
    let inboundKbpsAvg: Double?
    let inboundPlayoutDelayMsAvg: Double?
    let inboundTargetDelayMsAvg: Double?
    let inboundJitterMsAvg: Double?
    let inboundPacketsLostMax: Int?
    let inboundConcealedSamplesDelta: Int?
    let outboundKbpsAvg: Double?
    let outboundPacketsSentDelta: Int?
    let outboundEnergyDelta: Double?
    let remoteInboundRoundTripTimeMsAvg: Double?
    let remoteInboundJitterMsAvg: Double?
    let remoteInboundPacketsLostMax: Int?
}

struct LiveTrialColdConnect: Codable, Sendable {
    let signalingCreateAttachMs: Double?
    let videoIceConnectMs: Double?
    let audioPlaybackIceConnectMs: Double?
    let firstAudioRtpPacketMs: Double?
    let webRTCManagerAudioSetupMs: Double?
}

struct LiveTrialPlaybackSteady: Codable, Sendable {
    let sampleCount: Int
    let inboundAudioKbpsAvg: Double?
    let inboundAudioPlayoutDelayMsAvg: Double?
    let inboundAudioTargetDelayMsAvg: Double?
    let inboundAudioJitterMsAvg: Double?
    let inboundAudioPacketsLostMax: Int?
    let concealedSamplesDelta: Int?
    let audioIceRttMsAvg: Double?
    let outLatencyMs: Double?
    let estimatedKvmToEarMs: Double?
    let telemetry: AudioTelemetrySummary?
}

struct LiveTrialMicTransition: Codable, Sendable {
    let micToggleSetupMs: Double?
    let micEnabledObserved: Bool
    let videoFramesDroppedOrStalled: Bool
    let audioNotice: String?
}

struct LiveTrialDuplexSteady: Codable, Sendable {
    let sampleCount: Int
    let outboundAudioKbpsAvg: Double?
    let outboundAudioPacketsSentDelta: Int?
    let totalAudioEnergyDelta: Double?
    let remoteInboundRttMsAvg: Double?
    let remoteInboundJitterMsAvg: Double?
    let remoteInboundPacketsLostMax: Int?
    let inboundAudioPlayoutDelayMsAvg: Double?
    let inboundAudioJitterMsAvg: Double?
    let audioIceRttMsAvg: Double?
    let concealedSamplesDelta: Int?
    let inLatencyMs: Double?
    let outLatencyMs: Double?
    let estimatedMicToKvmTransportMs: Double?
    let estimatedKvmToEarMs: Double?
    let telemetry: AudioTelemetrySummary?
}

struct LiveTrialRapidToggle: Codable, Sendable {
    let cyclesAttempted: Int
    let cyclesSucceeded: Int
    let connectSuccessRate: Double
    let p50RecoveryMs: Double?
    let p95RecoveryMs: Double?
    let maxRecoveryMs: Double?
    let hungHandlesObserved: Int
}

struct LiveKVMTrialReport: Codable, Sendable {
    let trialIndex: Int
    let coldConnect: LiveTrialColdConnect
    let playbackSteady: LiveTrialPlaybackSteady
    let micTransition: LiveTrialMicTransition
    let duplexSteady: LiveTrialDuplexSteady
    let rapidToggle: LiveTrialRapidToggle
}

struct LiveKVMBenchmarkReport: Codable, Sendable {
    let timestampISO8601: String
    let host: String
    let port: Int
    let videoMode: String
    let useCustomAudioDeviceForSystemDefault: Bool
    let micNoiseCancellationMode: String
    let codeVADActivityMonitor: Bool
    let codeVADSilenceGate: Bool
    let admLabel: String
    let trialsRequested: Int
    let steadyStateDurationSec: Double
    let defaultInputLatencyMs: Double?
    let defaultOutputLatencyMs: Double?
    let opusSdpCheck: OpusSDPCheckReport?
    let activeCoreAudioDevicesDuringMic: [CoreAudioDeviceLatencyReport]
    let trials: [LiveKVMTrialReport]
}

struct AudioBenchmarkOutput: Codable, Sendable {
    let offline: OfflineBenchmarkReport?
    let liveKVM: LiveKVMBenchmarkReport?
    let liveKVMCustomADM: LiveKVMBenchmarkReport?
}

struct RTCStatsDeltaTracker {
    var lastTimestampSec: Double?
    var lastInboundBytes: Int64?
    var lastOutboundBytes: Int64?
    var lastJitterBufferDelaySec: Double?
    var lastJitterBufferEmittedCount: Double?

    mutating func parse(from report: RTCStatisticsReport, nowEpochSec: Double) -> WebRTCAudioStatsSnapshot {
        var inboundBytes: Int64?
        var inboundJitterSec: Double?
        var jitterBufferDelaySec: Double?
        var jitterBufferEmittedCount: Double?
        var inboundPacketsLost: Int?
        var inboundConcealedSamples: Int?

        var outboundBytes: Int64?
        var outboundPacketsSent: Int?
        var outboundEnergy: Double?

        var remoteInboundRttSec: Double?
        var remoteInboundJitterSec: Double?
        var remoteInboundPacketsLost: Int?

        var selectedPairId: String?
        for stat in report.statistics.values where stat.type == "transport" {
            if let pairId = stat.values["selectedCandidatePairId"] as? String {
                selectedPairId = pairId
                break
            }
        }

        var iceRttSec: Double?
        var fallbackNominatedRttSec: Double?

        for stat in report.statistics.values {
            let kind = (stat.values["kind"] as? String) ?? (stat.values["mediaType"] as? String)
            switch stat.type {
            case "candidate-pair":
                let isSelected = (stat.id == selectedPairId)
                    || ((stat.values["selected"] as? Bool) ?? (stat.values["selected"] as? NSNumber)?.boolValue ?? false)
                if isSelected, let rtt = (stat.values["currentRoundTripTime"] as? NSNumber)?.doubleValue {
                    iceRttSec = rtt
                } else if fallbackNominatedRttSec == nil {
                    let nominated = (stat.values["nominated"] as? Bool) ?? (stat.values["nominated"] as? NSNumber)?.boolValue ?? false
                    let state = stat.values["state"] as? String
                    if nominated && state == "succeeded",
                       let rtt = (stat.values["currentRoundTripTime"] as? NSNumber)?.doubleValue {
                        fallbackNominatedRttSec = rtt
                    }
                }
            case "inbound-rtp":
                guard kind == "audio" || kind == nil else { continue }
                if let b = (stat.values["bytesReceived"] as? NSNumber)?.int64Value {
                    inboundBytes = b
                    inboundJitterSec = (stat.values["jitter"] as? NSNumber)?.doubleValue
                    jitterBufferDelaySec = (stat.values["jitterBufferDelay"] as? NSNumber)?.doubleValue
                    jitterBufferEmittedCount = (stat.values["jitterBufferEmittedCount"] as? NSNumber)?.doubleValue
                    inboundPacketsLost = (stat.values["packetsLost"] as? NSNumber)?.intValue
                    inboundConcealedSamples = (stat.values["concealedSamples"] as? NSNumber)?.intValue
                }
            case "outbound-rtp":
                guard kind == "audio" || kind == nil else { continue }
                if let b = (stat.values["bytesSent"] as? NSNumber)?.int64Value {
                    outboundBytes = b
                    outboundPacketsSent = (stat.values["packetsSent"] as? NSNumber)?.intValue
                    outboundEnergy = (stat.values["totalAudioEnergy"] as? NSNumber)?.doubleValue
                }
            case "remote-inbound-rtp":
                guard kind == "audio" || kind == nil else { continue }
                remoteInboundRttSec = (stat.values["roundTripTime"] as? NSNumber)?.doubleValue
                remoteInboundJitterSec = (stat.values["jitter"] as? NSNumber)?.doubleValue
                remoteInboundPacketsLost = (stat.values["packetsLost"] as? NSNumber)?.intValue
            default:
                break
            }
        }

        let dt = lastTimestampSec.map { nowEpochSec - $0 }

        var inboundKbps: Double?
        if let inboundBytes, let prev = lastInboundBytes, let dt, dt > 0, inboundBytes >= prev {
            inboundKbps = (Double(inboundBytes - prev) * 8.0 / dt) / 1000.0
        }

        var outboundKbps: Double?
        if let outboundBytes, let prev = lastOutboundBytes, let dt, dt > 0, outboundBytes >= prev {
            outboundKbps = (Double(outboundBytes - prev) * 8.0 / dt) / 1000.0
        }

        var playoutDelayMs: Double?
        if let jitterBufferDelaySec, let jitterBufferEmittedCount, jitterBufferEmittedCount > 0 {
            if let prevDelay = lastJitterBufferDelaySec,
               let prevEmit = lastJitterBufferEmittedCount,
               jitterBufferDelaySec >= prevDelay,
               jitterBufferEmittedCount > prevEmit {
                playoutDelayMs = ((jitterBufferDelaySec - prevDelay) / (jitterBufferEmittedCount - prevEmit)) * 1000.0
            } else {
                playoutDelayMs = (jitterBufferDelaySec / jitterBufferEmittedCount) * 1000.0
            }
        }

        lastTimestampSec = nowEpochSec
        lastInboundBytes = inboundBytes
        lastOutboundBytes = outboundBytes
        lastJitterBufferDelaySec = jitterBufferDelaySec
        lastJitterBufferEmittedCount = jitterBufferEmittedCount

        return WebRTCAudioStatsSnapshot(
            timestampEpochSec: nowEpochSec,
            inboundKbps: inboundKbps,
            inboundPlayoutDelayMs: playoutDelayMs,
            inboundJitterMs: inboundJitterSec.map { $0 * 1000.0 },
            inboundPacketsLost: inboundPacketsLost,
            inboundConcealedSamples: inboundConcealedSamples,
            outboundKbps: outboundKbps,
            outboundPacketsSent: outboundPacketsSent,
            outboundAudioEnergy: outboundEnergy,
            remoteInboundRttMs: remoteInboundRttSec.map { $0 * 1000.0 },
            remoteInboundJitterMs: remoteInboundJitterSec.map { $0 * 1000.0 },
            remoteInboundPacketsLost: remoteInboundPacketsLost,
            iceRttMs: (iceRttSec ?? fallbackNominatedRttSec).map { $0 * 1000.0 }
        )
    }
}

enum BenchmarkMath {
    static func percentile(_ values: [Double], _ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let clamped = min(1.0, max(0.0, p))
        let idx = Int((Double(sorted.count - 1) * clamped).rounded())
        return sorted[idx]
    }

    static func average(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    static func median(_ values: [Double]) -> Double? {
        percentile(values, 0.5)
    }
}
#endif
