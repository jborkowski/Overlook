#if os(macOS)
import CoreAudio
import Foundation
@preconcurrency import WebRTC

enum WebRTCLoopbackProbe {
    static func run(durationSeconds: Double = 2.5) async -> WebRTCLoopbackReport {
        RTCInitializeSSL()

        let hasInput = CoreAudioHALProbe.defaultDeviceID(selector: kAudioHardwarePropertyDefaultInputDevice) != nil
        let hasOutput = CoreAudioHALProbe.defaultDeviceID(selector: kAudioHardwarePropertyDefaultOutputDevice) != nil
        guard hasOutput else {
            return WebRTCLoopbackReport(
                available: false,
                skippedReason: "No default CoreAudio output device available for WebRTC ADM loopback",
                setupMs: nil,
                durationSeconds: durationSeconds,
                sampleCount: 0,
                inboundKbpsAvg: nil,
                outboundKbpsAvg: nil,
                inboundPlayoutDelayMsAvg: nil,
                inboundJitterMsAvg: nil,
                inboundPacketsLostMax: nil,
                inboundConcealedSamplesDelta: nil,
                outboundPacketsSentDelta: nil,
                remoteInboundRttMsAvg: nil,
                remoteInboundJitterMsAvg: nil,
                remoteInboundPacketsLostMax: nil,
                iceRttMsAvg: nil,
                errorMessage: nil
            )
        }

        let factory = RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: RTCDefaultVideoDecoderFactory())
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.iceServers = []

        let constraints = RTCMediaConstraints(
            mandatoryConstraints: nil,
            optionalConstraints: nil
        )

        let delegateA = LoopbackPeerDelegate(name: "A")
        let delegateB = LoopbackPeerDelegate(name: "B")

        guard let pcA = factory.peerConnection(with: config, constraints: constraints, delegate: delegateA),
              let pcB = factory.peerConnection(with: config, constraints: constraints, delegate: delegateB) else {
            return WebRTCLoopbackReport(
                available: false,
                skippedReason: nil,
                setupMs: nil,
                durationSeconds: durationSeconds,
                sampleCount: 0,
                inboundKbpsAvg: nil,
                outboundKbpsAvg: nil,
                inboundPlayoutDelayMsAvg: nil,
                inboundJitterMsAvg: nil,
                inboundPacketsLostMax: nil,
                inboundConcealedSamplesDelta: nil,
                outboundPacketsSentDelta: nil,
                remoteInboundRttMsAvg: nil,
                remoteInboundJitterMsAvg: nil,
                remoteInboundPacketsLostMax: nil,
                iceRttMsAvg: nil,
                errorMessage: "Failed to create loopback RTCPeerConnections"
            )
        }

        defer {
            pcA.close()
            pcB.close()
        }

        delegateA.onIceCandidate = { [weak pcB] candidate in
            pcB?.add(candidate) { _ in }
        }
        delegateB.onIceCandidate = { [weak pcA] candidate in
            pcA?.add(candidate) { _ in }
        }
        delegateA.onRemoteAudioTrack = { track in
            track.source.volume = 0.0
        }
        delegateB.onRemoteAudioTrack = { track in
            track.source.volume = 0.0
        }

        if hasInput {
            let sourceA = factory.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
            sourceA.volume = 0.0
            let trackA = factory.audioTrack(with: sourceA, trackId: "loopback-a")
            _ = pcA.add(trackA, streamIds: ["loopback-stream-a"])

            let sourceB = factory.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
            sourceB.volume = 0.0
            let trackB = factory.audioTrack(with: sourceB, trackId: "loopback-b")
            _ = pcB.add(trackB, streamIds: ["loopback-stream-b"])
        } else {
            let initParams = RTCRtpTransceiverInit()
            initParams.direction = .sendRecv
            _ = pcA.addTransceiver(of: .audio, init: initParams)
        }

        let startNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        do {
            let offer = try await pcA.offer(for: RTCMediaConstraints(
                mandatoryConstraints: ["OfferToReceiveAudio": "true"],
                optionalConstraints: nil
            ))
            try await pcA.setLocalDescription(offer)
            try await pcB.setRemoteDescription(offer)

            let answer = try await pcB.answer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
            try await pcB.setLocalDescription(answer)
            try await pcA.setRemoteDescription(answer)

            try await waitForConnected(delegateA: delegateA, delegateB: delegateB, timeoutSeconds: 5.0)
        } catch {
            return WebRTCLoopbackReport(
                available: false,
                skippedReason: nil,
                setupMs: nil,
                durationSeconds: durationSeconds,
                sampleCount: 0,
                inboundKbpsAvg: nil,
                outboundKbpsAvg: nil,
                inboundPlayoutDelayMsAvg: nil,
                inboundJitterMsAvg: nil,
                inboundPacketsLostMax: nil,
                inboundConcealedSamplesDelta: nil,
                outboundPacketsSentDelta: nil,
                remoteInboundRttMsAvg: nil,
                remoteInboundJitterMsAvg: nil,
                remoteInboundPacketsLostMax: nil,
                iceRttMsAvg: nil,
                errorMessage: "Loopback handshake failed: \(error.localizedDescription)"
            )
        }
        let setupMs = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- startNs) / 1_000_000.0

        var tracker = RTCStatsDeltaTracker()
        var snapshots: [WebRTCAudioStatsSnapshot] = []
        let intervalNs: UInt64 = 500_000_000
        let sampleIterations = max(2, Int((durationSeconds / 0.5).rounded()))

        for i in 0..<sampleIterations {
            if i > 0 {
                try? await Task.sleep(nanoseconds: intervalNs)
            }
            let report = await pcA.statistics()
            let nowSec = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000.0
            snapshots.append(tracker.parse(from: report, nowEpochSec: nowSec))
        }

        let firstConcealed = snapshots.compactMap(\.inboundConcealedSamples).first
        let lastConcealed = snapshots.compactMap(\.inboundConcealedSamples).last
        let concealedDelta = (firstConcealed != nil && lastConcealed != nil) ? max(0, lastConcealed! - firstConcealed!) : nil

        let firstPackets = snapshots.compactMap(\.outboundPacketsSent).first
        let lastPackets = snapshots.compactMap(\.outboundPacketsSent).last
        let packetsDelta = (firstPackets != nil && lastPackets != nil) ? max(0, lastPackets! - firstPackets!) : nil

        return WebRTCLoopbackReport(
            available: true,
            skippedReason: hasInput ? nil : "No default input device; ran audio transceiver signaling loopback only",
            setupMs: setupMs,
            durationSeconds: durationSeconds,
            sampleCount: snapshots.count,
            inboundKbpsAvg: BenchmarkMath.average(snapshots.compactMap(\.inboundKbps)),
            outboundKbpsAvg: BenchmarkMath.average(snapshots.compactMap(\.outboundKbps)),
            inboundPlayoutDelayMsAvg: BenchmarkMath.average(snapshots.compactMap(\.inboundPlayoutDelayMs)),
            inboundJitterMsAvg: BenchmarkMath.average(snapshots.compactMap(\.inboundJitterMs)),
            inboundPacketsLostMax: snapshots.compactMap(\.inboundPacketsLost).max(),
            inboundConcealedSamplesDelta: concealedDelta,
            outboundPacketsSentDelta: packetsDelta,
            remoteInboundRttMsAvg: BenchmarkMath.average(snapshots.compactMap(\.remoteInboundRttMs)),
            remoteInboundJitterMsAvg: BenchmarkMath.average(snapshots.compactMap(\.remoteInboundJitterMs)),
            remoteInboundPacketsLostMax: snapshots.compactMap(\.remoteInboundPacketsLost).max(),
            iceRttMsAvg: BenchmarkMath.average(snapshots.compactMap(\.iceRttMs)),
            errorMessage: nil
        )
    }

    private static func waitForConnected(
        delegateA: LoopbackPeerDelegate,
        delegateB: LoopbackPeerDelegate,
        timeoutSeconds: Double
    ) async throws {
        let deadlineNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + UInt64(timeoutSeconds * 1_000_000_000.0)
        while clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadlineNs {
            if delegateA.isConnected && delegateB.isConnected {
                return
            }
            if delegateA.hasFailed || delegateB.hasFailed {
                throw NSError(domain: "AudioPipelineBenchmark", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: "Loopback ICE connection failed",
                ])
            }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw NSError(domain: "AudioPipelineBenchmark", code: 2, userInfo: [
            NSLocalizedDescriptionKey: "Timed out waiting for loopback ICE connection",
        ])
    }
}

private final class LoopbackPeerDelegate: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
    let name: String
    private let lock = NSLock()
    private var _iceState: RTCIceConnectionState = .new
    var onIceCandidate: ((RTCIceCandidate) -> Void)?
    var onRemoteAudioTrack: ((RTCAudioTrack) -> Void)?

    init(name: String) {
        self.name = name
    }

    var isConnected: Bool {
        lock.withLock { _iceState == .connected || _iceState == .completed }
    }

    var hasFailed: Bool {
        lock.withLock { _iceState == .failed || _iceState == .closed }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCIceConnectionState) {
        lock.withLock { _iceState = stateChanged }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCIceGatheringState) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        onIceCandidate?(candidate)
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams: [RTCMediaStream]) {
        if let audioTrack = rtpReceiver.track as? RTCAudioTrack {
            onRemoteAudioTrack?(audioTrack)
        }
    }
}
#endif
