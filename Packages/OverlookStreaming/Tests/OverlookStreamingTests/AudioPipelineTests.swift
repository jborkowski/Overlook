import CryptoKit
import Foundation
import Network
import OverlookDevice
import Security
import Synchronization
import Testing
@testable import OverlookStreaming
#if os(macOS)
import AudioUnit
import CoreAudio
import OverlookWebRTCBridge
#endif
#if canImport(WebRTC)
@preconcurrency import WebRTC
#elseif canImport(LiveKitWebRTC)
@preconcurrency import LiveKitWebRTC
#endif

// MARK: - CoreAudioDevices (macOS)

#if os(macOS)
@Suite
struct CoreAudioDevicesTests {
    struct LatencyCase: Sendable {
        let device: UInt32
        let stream: UInt32
        let safety: UInt32
        let buffer: UInt32
        let sampleRate: Double
        let expected: TimeInterval
    }

    @Test(arguments: [
        LatencyCase(device: 120, stream: 2404, safety: 64, buffer: 128, sampleRate: 48_000, expected: Double(120 + 2404 + 64 + 128) / 48_000.0),
        LatencyCase(device: 0, stream: 0, safety: 0, buffer: 256, sampleRate: 44_100, expected: 256.0 / 44_100.0),
        LatencyCase(device: 100, stream: 200, safety: 50, buffer: 128, sampleRate: 0, expected: 0),
        LatencyCase(device: 100, stream: 200, safety: 50, buffer: 128, sampleRate: -48_000, expected: 0),
        LatencyCase(device: 100, stream: 200, safety: 50, buffer: 128, sampleRate: .nan, expected: 0),
        LatencyCase(device: 100, stream: 200, safety: 50, buffer: 128, sampleRate: .infinity, expected: 0),
    ])
    func computeTotalLatencySecondsMathAndGuards(testCase: LatencyCase) {
        let actual = AudioHardwareLatencyInfo.computeTotalLatencySeconds(
            deviceLatencyFrames: testCase.device,
            streamLatencyFrames: testCase.stream,
            safetyOffsetFrames: testCase.safety,
            bufferFrameSizeFrames: testCase.buffer,
            sampleRate: testCase.sampleRate
        )
        #expect(abs(actual - testCase.expected) < 1e-12)
    }

    @Test
    func privateAggregateFilteringAndUnknownDeviceTolerance() {
        #expect(CoreAudioDevices.isPrivateAggregateDevice(
            deviceID: AudioDeviceID(kAudioObjectUnknown),
            uid: "com.apple.AUVPAggregate-1",
            name: "AUVPAggregate",
            hasInput: true,
            hasOutput: true
        ))
        #expect(CoreAudioDevices.isPrivateAggregateDevice(
            deviceID: AudioDeviceID(kAudioObjectUnknown),
            uid: "VPIOAggregateDevice",
            name: "Aggregate",
            hasInput: true,
            hasOutput: false
        ))
        #expect(CoreAudioDevices.isPrivateAggregateDevice(
            deviceID: AudioDeviceID(kAudioObjectUnknown),
            uid: "zero-channels",
            name: "Empty",
            hasInput: false,
            hasOutput: false
        ))
        #expect(!CoreAudioDevices.isPrivateAggregateDevice(
            deviceID: AudioDeviceID(kAudioObjectUnknown),
            uid: "BuiltInMicrophoneDevice",
            name: "MacBook Pro Microphone",
            hasInput: true,
            hasOutput: false
        ))

        let filtered = CoreAudioDevices.listDevices(excludingPrivateAggregates: true)
        for device in filtered {
            #expect(!device.uid.contains("AUVPAggregate"))
            #expect(!device.uid.contains("VPIOAggregate"))
            #expect(!device.name.contains("AUVPAggregate"))
            #expect(!device.name.contains("VPIOAggregate"))
            #expect(device.hasInput || device.hasOutput)

            if device.hasInput, let info = CoreAudioDevices.latencyInfo(for: device.id, scope: kAudioDevicePropertyScopeInput) {
                #expect(info.sampleRate > 0)
                #expect(info.channelCount > 0)
                #expect(info.totalHardwareLatencySeconds >= 0)
            }
            if device.hasOutput, let info = CoreAudioDevices.latencyInfo(for: device.id, scope: kAudioDevicePropertyScopeOutput) {
                #expect(info.sampleRate > 0)
                #expect(info.channelCount > 0)
                #expect(info.totalHardwareLatencySeconds >= 0)
            }
        }

        let unknown = AudioDeviceID(kAudioObjectUnknown)
        #expect(CoreAudioDevices.latencyInfo(for: unknown, scope: kAudioDevicePropertyScopeInput) == nil)
        #expect(CoreAudioDevices.latencyInfo(for: unknown, scope: kAudioDevicePropertyScopeOutput) == nil)
        #expect(CoreAudioDevices.setBufferFrameSize(128, on: unknown, scope: kAudioDevicePropertyScopeOutput) == 0)
        #expect(CoreAudioDevices.transportType(for: unknown) == 0)
        #expect(!CoreAudioDevices.isBluetoothDevice(unknown))
        #expect(CoreAudioDevices.deviceID(forUID: "") == nil)
        #expect(CoreAudioDevices.deviceID(forUID: "overlook-nonexistent-uid-\(UUID().uuidString)") == nil)
        _ = CoreAudioDevices.preferredNonBluetoothInputDevice(excludingDeviceID: unknown)
    }
}

// MARK: - WebRTCAudioDevice (macOS)

private struct SendableBlockBox: @unchecked Sendable {
    let run: () -> Void
}

private final class MockRTCAudioDeviceDelegate: NSObject, RTCAudioDeviceDelegate, @unchecked Sendable {
    let admQueue = DispatchQueue(label: "overlook.test.adm")
    let outputParamChanges = Mutex(0)
    let inputParamChanges = Mutex(0)
    let outputInterruptions = Mutex(0)
    let inputInterruptions = Mutex(0)

    var preferredInputSampleRate: Double { 48_000 }
    var preferredInputIOBufferDuration: TimeInterval { 0.005 }
    var preferredOutputSampleRate: Double { 48_000 }
    var preferredOutputIOBufferDuration: TimeInterval { 0.005 }

    var getPlayoutData: RTCAudioDeviceGetPlayoutDataBlock {
        { actionFlags, _, _, _, outputData in
            let list = UnsafeMutableAudioBufferListPointer(outputData)
            for buffer in list {
                if let data = buffer.mData, buffer.mDataByteSize > 0 {
                    memset(data, 0, Int(buffer.mDataByteSize))
                }
            }
            actionFlags.pointee.insert(.unitRenderAction_OutputIsSilence)
            return noErr
        }
    }

    var deliverRecordedData: RTCAudioDeviceDeliverRecordedDataBlock {
        { _, _, _, _, _, _, _ in noErr }
    }

    func notifyAudioInputParametersChange() {
        inputParamChanges.withLock { $0 += 1 }
    }

    func notifyAudioOutputParametersChange() {
        outputParamChanges.withLock { $0 += 1 }
    }

    func notifyAudioInputInterrupted() {
        inputInterruptions.withLock { $0 += 1 }
    }

    func notifyAudioOutputInterrupted() {
        outputInterruptions.withLock { $0 += 1 }
    }

    func dispatchAsync(_ block: @escaping () -> Void) {
        let box = SendableBlockBox(run: block)
        admQueue.async {
            box.run()
        }
    }

    func dispatchSync(_ block: @escaping () -> Void) {
        admQueue.sync(execute: block)
    }
}

@Suite
struct WebRTCAudioDeviceTests {
    @Test
    func missingOrInvalidUIDsLifecycleChannelClampingAndHotSwapTolerance() async throws {
        let delegate = MockRTCAudioDeviceDelegate()
        let audioDevice = WebRTCAudioDevice(
            inputDeviceUID: "invalid-input-uid-\(UUID().uuidString)",
            outputDeviceUID: "invalid-output-uid-\(UUID().uuidString)"
        )

        // Pre-initialize lifecycle calls return false cleanly without crashing.
        #expect(!audioDevice.isInitialized)
        #expect(!audioDevice.initializePlayout())
        #expect(!audioDevice.initializeRecording())

        // Initialize on the mock ADM thread.
        let initResult = Mutex(false)
        delegate.dispatchSync {
            initResult.withLock { $0 = audioDevice.initialize(with: delegate) }
        }
        #expect(initResult.withLock { $0 })
        #expect(audioDevice.isInitialized)

        let hasDefaultOutput = CoreAudioDevices.defaultOutputDeviceID() != nil
        let playoutInitOK = audioDevice.initializePlayout()
        if hasDefaultOutput {
            #expect(playoutInitOK)
            #expect(audioDevice.isPlayoutInitialized)
            #expect((1...2).contains(audioDevice.outputNumberOfChannels))
            #expect(audioDevice.deviceOutputSampleRate > 0)
            #expect(audioDevice.outputIOBufferDuration > 0)
            #expect(audioDevice.outputLatency >= 0)

            let startOK = audioDevice.startPlayout()
            #expect(startOK)
            #expect(audioDevice.isPlaying)
            #expect(audioDevice.stopPlayout())
            #expect(!audioDevice.isPlaying)
        } else {
            #expect(!playoutInitOK)
            #expect((1...2).contains(audioDevice.outputNumberOfChannels))
        }

        // Reconfigure and service-restart handlers must tolerate unknown devices and headless state safely.
        let reconfigured = audioDevice.reconfigureDevices(inputUID: "", outputUID: nil)
        if hasDefaultOutput {
            #expect(reconfigured)
            #expect((1...2).contains(audioDevice.outputNumberOfChannels))
            #expect(delegate.outputInterruptions.withLock { $0 } >= 1)
            #expect(delegate.outputParamChanges.withLock { $0 } >= 1)
        }
        audioDevice.handleCoreAudioServiceRestarted()
        delegate.dispatchSync {}

        // Device property notification with unchanged active devices and parameters must not interrupt audio.
        let outputInterruptionsBefore = delegate.outputInterruptions.withLock { $0 }
        let inputInterruptionsBefore = delegate.inputInterruptions.withLock { $0 }
        audioDevice.handleDevicePropertyChanged(AudioDeviceID(kAudioObjectUnknown))
        delegate.dispatchSync {}
        #expect(delegate.outputInterruptions.withLock { $0 } == outputInterruptionsBefore)
        #expect(delegate.inputInterruptions.withLock { $0 } == inputInterruptionsBefore)

        #expect(audioDevice.terminateDevice())
        #expect(!audioDevice.isInitialized)
        #expect(!audioDevice.isPlayoutInitialized)
        #expect(!audioDevice.isPlaying)
        #expect(!audioDevice.isRecordingInitialized)
        #expect(!audioDevice.isRecording)
        #expect(audioDevice.activeInputDeviceID == AudioDeviceID(kAudioObjectUnknown))
        #expect(audioDevice.activeOutputDeviceID == AudioDeviceID(kAudioObjectUnknown))
    }

    @Test
    func recordingFallbackWhenDefaultInputIsAbsentOrPresent() {
        let delegate = MockRTCAudioDeviceDelegate()
        let audioDevice = WebRTCAudioDevice(inputDeviceUID: nil, outputDeviceUID: nil)
        delegate.dispatchSync {
            _ = audioDevice.initialize(with: delegate)
        }
        defer { _ = audioDevice.terminateDevice() }

        let defaultInput = CoreAudioDevices.defaultInputDeviceID()
        let expectedRecordable = defaultInput.flatMap {
            CoreAudioDevices.latencyInfo(for: $0, scope: kAudioDevicePropertyScopeInput)
        } != nil

        let recInit = audioDevice.initializeRecording()
        #expect(recInit == expectedRecordable)
        if recInit {
            #expect((1...2).contains(audioDevice.inputNumberOfChannels))
            #expect(audioDevice.deviceInputSampleRate > 0)
            #expect(audioDevice.inputLatency >= 0)
            if audioDevice.startRecording() {
                #expect(audioDevice.isRecording)
                #expect(audioDevice.stopRecording())
                #expect(!audioDevice.isRecording)
            }
        }
    }
}
#endif

// MARK: - Opus SDP Answer Tuning

#if canImport(WebRTC) || canImport(LiveKitWebRTC)
@Suite
struct OpusSDPTuningTests {
    @Test(arguments: [true, false])
    func enforcesVoiceFirstOpusFmtpAndPreservesNonConflictingParams(stereoPlayback: Bool) {
        let sdp = [
            "v=0",
            "o=- 1 2 IN IP4 127.0.0.1",
            "s=-",
            "m=audio 9 UDP/TLS/RTP/SAVPF 111 0",
            "a=rtpmap:111 opus/48000/2",
            "a=fmtp:111 maxaveragebitrate=64000;usedtx=1;stereo=1;sprop-stereo=1;cbr=0",
            "a=rtpmap:0 PCMU/8000",
            "a=fmtp:0 annexb=no",
        ].joined(separator: "\r\n") + "\r\n"

        let tuned = WebRTCManager.tunedAudioAnswerSDP(sdp, stereoPlayback: stereoPlayback)
        #expect(tuned.hasSuffix("\r\n"))

        let lines = tuned.components(separatedBy: "\r\n")
        let opusFmtp = lines.first { $0.hasPrefix("a=fmtp:111 ") }
        #expect(opusFmtp == "a=fmtp:111 maxaveragebitrate=64000;usedtx=0;stereo=\(stereoPlayback ? 1 : 0);sprop-stereo=0;cbr=0;minptime=10;useinbandfec=1")

        // Non-Opus codec fmtp must remain untouched.
        #expect(lines.contains("a=fmtp:0 annexb=no"))
    }

    @Test
    func insertsFmtpWhenMissingAfterOpusRtpmapAndClampsPtime() {
        let sdp = [
            "v=0",
            "m=video 9 UDP/TLS/RTP/SAVPF 96",
            "a=rtpmap:96 H264/90000",
            "a=fmtp:96 profile-level-id=42e01f",
            "m=audio 9 UDP/TLS/RTP/SAVPF 111 8",
            "a=rtpmap:111 opus/48000/2",
            "a=rtpmap:8 PCMA/8000",
        ].joined(separator: "\n")

        let tuned = WebRTCManager.tunedAudioAnswerSDP(sdp, stereoPlayback: false, lowLatencyPtimeMs: 2)
        #expect(!tuned.contains("\r\n"))
        #expect(!tuned.hasSuffix("\n"))

        let lines = tuned.components(separatedBy: "\n")
        guard let rtpmapIndex = lines.firstIndex(of: "a=rtpmap:111 opus/48000/2") else {
            Issue.record("Missing opus rtpmap line")
            return
        }
        #expect(lines[rtpmapIndex + 1] == "a=fmtp:111 minptime=5;useinbandfec=1;usedtx=0;stereo=0;sprop-stereo=0")
        #expect(lines.contains("a=fmtp:96 profile-level-id=42e01f"))
        #expect(!lines.contains(where: { $0.hasPrefix("a=fmtp:8") }))
    }

    @Test
    func leavesSdpUnchangedWhenOpusIsAbsent() {
        let pcmuOnly = "v=0\r\nm=audio 9 RTP/AVP 0\r\na=rtpmap:0 PCMU/8000\r\n"
        #expect(WebRTCManager.tunedAudioAnswerSDP(pcmuOnly, stereoPlayback: true) == pcmuOnly)
    }
}

// MARK: - AudioPipelineTelemetry & StreamHealth Parsing

@Suite
struct AudioTelemetryParsingTests {
    @Test
    @MainActor
    func parsesInboundOutboundRemoteInboundAndCandidatePairFallbacks() {
        var tracker = InboundRTPTracker()

        // Sample 1: transport.selectedCandidatePairId selects pair-selected over another pair.
        let sample1: [RTCStatisticEntry] = [
            RTCStatisticEntry(
                id: "transport-0",
                type: "transport",
                values: ["selectedCandidatePairId": "pair-selected"]
            ),
            RTCStatisticEntry(
                id: "pair-other",
                type: "candidate-pair",
                values: ["currentRoundTripTime": 0.099, "selected": true]
            ),
            RTCStatisticEntry(
                id: "pair-selected",
                type: "candidate-pair",
                values: ["currentRoundTripTime": 0.014]
            ),
            RTCStatisticEntry(
                id: "in-audio",
                type: "inbound-rtp",
                values: [
                    "kind": "audio",
                    "bytesReceived": Int64(10_000),
                    "jitter": 0.004,
                    "jitterBufferDelay": 0.20,
                    "jitterBufferTargetDelay": 0.10,
                    "jitterBufferEmittedCount": 10.0,
                    "packetsLost": 1,
                    "concealedSamples": 48,
                ]
            ),
            RTCStatisticEntry(
                id: "out-audio",
                type: "outbound-rtp",
                values: [
                    "kind": "audio",
                    "bytesSent": Int64(5_000),
                    "packetsSent": 40,
                    "totalAudioEnergy": 0.25,
                ]
            ),
            RTCStatisticEntry(
                id: "remote-in-audio",
                type: "remote-inbound-rtp",
                values: [
                    "kind": "audio",
                    "roundTripTime": 0.018,
                    "jitter": 0.003,
                    "packetsLost": 2,
                ]
            ),
        ]

        let first = WebRTCManager.parseAudioStatistics(from: sample1, now: 100.0, tracker: &tracker)
        #expect(first == AudioRTPStatsSnapshot(
            inboundKbps: nil,
            inboundPlayoutDelayMs: 20,
            inboundTargetDelayMs: 10,
            inboundJitterMs: 4,
            inboundPacketsLost: 1,
            inboundConcealedSamples: 48,
            outboundKbps: nil,
            outboundPacketsSent: 40,
            outboundEnergy: 0.25,
            remoteInboundRoundTripTimeMs: 18,
            remoteInboundJitterMs: 3,
            remoteInboundPacketsLost: 2,
            iceRoundTripTimeMs: 14
        ))

        // Sample 2 (+2s): validates windowed kbps & windowed playout/target delay deltas + legacy `selected` fallback.
        let sample2: [RTCStatisticEntry] = [
            RTCStatisticEntry(
                id: "pair-legacy",
                type: "candidate-pair",
                values: ["currentRoundTripTime": 0.022, "selected": true]
            ),
            RTCStatisticEntry(
                id: "in-audio",
                type: "inbound-rtp",
                values: [
                    "mediaType": "audio",
                    "bytesReceived": Int64(26_000), // +16,000 B in 2 s -> 64 kbps
                    "jitter": 0.006,
                    "jitterBufferDelay": 0.44, // +0.24 s over +20 emitted -> 12 ms
                    "jitterBufferTargetDelay": 0.30, // +0.20 s over +20 emitted -> 10 ms
                    "jitterBufferEmittedCount": 30.0,
                    "packetsLost": 2,
                    "concealedSamples": 96,
                ]
            ),
            RTCStatisticEntry(
                id: "out-audio",
                type: "outbound-rtp",
                values: [
                    "mediaType": "audio",
                    "bytesSent": Int64(13_000), // +8,000 B in 2 s -> 32 kbps
                    "packetsSent": 90,
                    "totalAudioEnergy": 0.50,
                ]
            ),
            RTCStatisticEntry(
                id: "remote-in-audio",
                type: "remote-inbound-rtp",
                values: [
                    "mediaType": "audio",
                    "roundTripTime": 0.021,
                    "jitter": 0.005,
                    "packetsLost": 3,
                ]
            ),
        ]

        let second = WebRTCManager.parseAudioStatistics(from: sample2, now: 102.0, tracker: &tracker)
        #expect(second == AudioRTPStatsSnapshot(
            inboundKbps: 64,
            inboundPlayoutDelayMs: 12,
            inboundTargetDelayMs: 10,
            inboundJitterMs: 6,
            inboundPacketsLost: 2,
            inboundConcealedSamples: 96,
            outboundKbps: 32,
            outboundPacketsSent: 90,
            outboundEnergy: 0.50,
            remoteInboundRoundTripTimeMs: 21,
            remoteInboundJitterMs: 5,
            remoteInboundPacketsLost: 3,
            iceRoundTripTimeMs: 22
        ))

        // Sample 3: nominated && state == "succeeded" fallback when transport and selected are absent.
        let sample3: [RTCStatisticEntry] = [
            RTCStatisticEntry(
                id: "pair-unselected",
                type: "candidate-pair",
                values: ["currentRoundTripTime": 0.090, "nominated": false, "state": "succeeded"]
            ),
            RTCStatisticEntry(
                id: "pair-nominated",
                type: "candidate-pair",
                values: ["currentRoundTripTime": 0.011, "nominated": true, "state": "succeeded"]
            ),
        ]
        let third = WebRTCManager.parseAudioStatistics(from: sample3, now: 104.0, tracker: &tracker)
        #expect(third?.iceRoundTripTimeMs == 11)

        // Apply to WebRTCManager and confirm clearing nil resets dynamic RTP fields without wiping ICE state.
        let suite = "Overlook.AudioTelemetry.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let rtc = WebRTCManager(audioDefaults: defaults, requestMicrophoneAccess: { false })
        rtc.audioTelemetry.audioIceState = "connected"
        rtc.audioTelemetry.hardwareOutputLatencyMs = 8.5
        rtc.applyAudioStats(second)

        #expect(rtc.inboundAudioKbps == 64)
        #expect(rtc.inboundAudioPlayoutDelayMs == 12)
        #expect(rtc.inboundAudioJitterMs == 6)
        #expect(rtc.inboundAudioPacketsLost == 2)
        #expect(rtc.audioIceCurrentRoundTripTimeMs == 22)
        #expect(rtc.audioTelemetry.outboundKbps == 32)
        #expect(rtc.audioTelemetry.remoteInboundRoundTripTimeMs == 21)
        #expect(rtc.audioTelemetry.inboundConcealedSamples == 96)

        rtc.applyAudioStats(nil)
        #expect(rtc.inboundAudioKbps == nil)
        #expect(rtc.audioTelemetry.outboundKbps == nil)
        #expect(rtc.audioTelemetry.remoteInboundRoundTripTimeMs == nil)
        #expect(rtc.audioTelemetry.audioIceState == "connected")
        #expect(rtc.audioTelemetry.hardwareOutputLatencyMs == 8.5)
    }
}

// MARK: - Scoped Audio ICE Recovery & Signaling Error Hygiene (macOS)

#if os(macOS)
private struct TestTLSIdentity: @unchecked Sendable {
    let nwIdentity: sec_identity_t
}

private func makeLoopbackTLSIdentity() throws -> TestTLSIdentity {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("overlook-rtc-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let keyPath = tempDir.appendingPathComponent("key.pem").path
    let certPath = tempDir.appendingPathComponent("cert.pem").path
    let p12Path = tempDir.appendingPathComponent("id.p12").path

    func runOpenSSL(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = arguments
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    try runOpenSSL([
        "req", "-x509", "-newkey", "rsa:2048",
        "-keyout", keyPath, "-out", certPath,
        "-days", "1", "-nodes", "-subj", "/CN=127.0.0.1",
    ])
    try runOpenSSL([
        "pkcs12", "-export", "-out", p12Path,
        "-inkey", keyPath, "-in", certPath,
        "-passout", "pass:testpass",
    ])

    let p12Data = try Data(contentsOf: URL(fileURLWithPath: p12Path))
    var items: CFArray?
    let status = SecPKCS12Import(
        p12Data as CFData,
        [
            kSecImportExportPassphrase as String: "testpass",
            kSecImportToMemoryOnly as String: kCFBooleanTrue!,
        ] as CFDictionary,
        &items
    )
    try #require(status == errSecSuccess)
    let dicts = try #require(items as? [[String: Any]])
    let first = try #require(dicts.first)
    let secIdentity = first[kSecImportItemIdentity as String] as! SecIdentity
    let nwIdentity = try #require(sec_identity_create(secIdentity))
    return TestTLSIdentity(nwIdentity: nwIdentity)
}

private final class LoopbackJanusServer: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
    enum OfferMode: Sendable {
        case validVideoAndBadAudio
        case badVideo
        case validVideoAndValidAudio
    }

    private final class StateBox: @unchecked Sendable {
        let lock = NSLock()
        var connections: [NWConnection] = []
        var receivedStartHandleIDs: [Int] = []
        var attachedHandles: [Int] = []
        var audioWatchHandleIDs: [Int] = []
        var currentAudioHandleID: Int?
        var videoPeer: RTCPeerConnection?
        var audioPeer: RTCPeerConnection?
        var pendingVideoCandidates: [RTCIceCandidate] = []
        var pendingAudioCandidates: [RTCIceCandidate] = []
        var hasSetRemoteVideoAnswer = false
        var hasSetRemoteAudioAnswer = false
    }

    private let offerMode: OfferMode
    private let listener: NWListener
    private let queue = DispatchQueue(label: "overlook.test.janus")
    private let state = StateBox()
    private let factory: RTCPeerConnectionFactory

    var port: UInt16? { listener.port?.rawValue }

    init?(offerMode: OfferMode, identity: TestTLSIdentity) async {
        self.offerMode = offerMode
        RTCInitializeSSL()
        self.factory = RTCPeerConnectionFactory()

        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        wsOptions.setClientRequestHandler(queue) { _, _ in
            NWProtocolWebSocket.Response(status: .accept, subprotocol: "janus-protocol", additionalHeaders: nil)
        }

        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, identity.nwIdentity)

        let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        params.allowLocalEndpointReuse = true

        guard let listener = try? NWListener(using: params, on: .any) else { return nil }
        self.listener = listener
        super.init()

        let ready = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { state in
                let first: Bool
                switch state {
                case .ready:
                    first = resumed.withLock { guard !$0 else { return false }; $0 = true; return true }
                    if first { continuation.resume(returning: true) }
                case .failed, .cancelled:
                    first = resumed.withLock { guard !$0 else { return false }; $0 = true; return true }
                    if first { continuation.resume(returning: false) }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }
            listener.start(queue: self.queue)
        }
        guard ready else {
            listener.cancel()
            return nil
        }
    }

    func stop() {
        listener.cancel()
        let (conns, vPeer, aPeer) = state.lock.withLock { () -> ([NWConnection], RTCPeerConnection?, RTCPeerConnection?) in
            let c = state.connections
            state.connections.removeAll()
            let v = state.videoPeer
            let a = state.audioPeer
            state.videoPeer = nil
            state.audioPeer = nil
            return (c, v, a)
        }
        conns.forEach { $0.cancel() }
        vPeer?.close()
        aPeer?.close()
    }

    var startHandleIDs: [Int] {
        state.lock.withLock { state.receivedStartHandleIDs }
    }

    var attachedHandleIDs: [Int] {
        state.lock.withLock { state.attachedHandles }
    }

    var audioWatchHandles: [Int] {
        state.lock.withLock { state.audioWatchHandleIDs }
    }

    private func accept(_ conn: NWConnection) {
        state.lock.withLock { state.connections.append(conn) }
        conn.start(queue: queue)
        receiveNext(on: conn)
    }

    private func sendJSON(_ object: [String: Any], on conn: NWConnection) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "janus", metadata: [meta])
        conn.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func receiveNext(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            if let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                if meta.opcode == .close {
                    conn.cancel()
                    return
                }
                if meta.opcode == .text, let data {
                    self.handleClientJSON(data, on: conn)
                }
            }
            if error == nil {
                self.receiveNext(on: conn)
            }
        }
    }

    private func handleClientJSON(_ data: Data, on conn: NWConnection) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let janus = json["janus"] as? String else { return }
        let tx = json["transaction"] as? String ?? ""

        switch janus {
        case "create":
            sendJSON(["janus": "success", "transaction": tx, "data": ["id": 100]], on: conn)

        case "attach":
            let handleID = state.lock.withLock { () -> Int in
                let next = state.attachedHandles.isEmpty ? 200 : 300 + state.attachedHandles.count
                state.attachedHandles.append(next)
                if next >= 300 {
                    state.currentAudioHandleID = next
                }
                return next
            }
            sendJSON(["janus": "success", "transaction": tx, "data": ["id": handleID]], on: conn)

        case "message":
            let handleID = json["handle_id"] as? Int ?? 0
            let body = json["body"] as? [String: Any]
            let request = body?["request"] as? String

            if request == "watch" {
                sendJSON(["janus": "ack", "transaction": tx], on: conn)
                if handleID == 200 {
                    if offerMode == .badVideo {
                        sendJSON([
                            "janus": "event",
                            "sender": 200,
                            "jsep": ["type": "offer", "sdp": "v=0\r\ninvalid-video-sdp\r\n"],
                        ], on: conn)
                    } else {
                        sendRealOffer(isAudio: false, handleID: 200, on: conn)
                    }
                } else if handleID >= 300 {
                    state.lock.withLock { state.audioWatchHandleIDs.append(handleID) }
                    if offerMode == .validVideoAndBadAudio {
                        sendJSON([
                            "janus": "event",
                            "sender": handleID,
                            "jsep": ["type": "offer", "sdp": "v=0\r\ninvalid-audio-sdp\r\n"],
                        ], on: conn)
                    } else if offerMode == .validVideoAndValidAudio {
                        sendRealOffer(isAudio: true, handleID: handleID, on: conn)
                    }
                }
            } else if request == "start", let jsep = json["jsep"] as? [String: Any], let sdp = jsep["sdp"] as? String {
                state.lock.withLock { state.receivedStartHandleIDs.append(handleID) }
                sendJSON(["janus": "ack", "transaction": tx], on: conn)
                applyRemoteAnswer(sdp: sdp, isAudio: handleID >= 300)
            }

        case "trickle":
            let handleID = json["handle_id"] as? Int ?? 0
            guard let candidateObj = json["candidate"] as? [String: Any],
                  (candidateObj["completed"] as? Bool) != true,
                  let sdp = candidateObj["candidate"] as? String else { return }
            let mid = candidateObj["sdpMid"] as? String
            let mLine = Int32((candidateObj["sdpMLineIndex"] as? Int) ?? 0)
            let ice = RTCIceCandidate(sdp: sdp, sdpMLineIndex: mLine, sdpMid: mid)
            addRemoteCandidate(ice, isAudio: handleID >= 300)

        default:
            break
        }
    }

    private func sendRealOffer(isAudio: Bool, handleID: Int, on conn: NWConnection) {
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: self) else { return }

        if isAudio {
            let source = factory.audioSource(with: constraints)
            let track = factory.audioTrack(with: source, trackId: "srv-audio")
            _ = pc.add(track, streamIds: ["srv"])
            let previousAudioPeer = state.lock.withLock { () -> RTCPeerConnection? in
                let prev = state.audioPeer
                state.audioPeer = pc
                state.currentAudioHandleID = handleID
                state.hasSetRemoteAudioAnswer = false
                state.pendingAudioCandidates.removeAll()
                return prev
            }
            previousAudioPeer?.close()
        } else {
            let source = factory.videoSource()
            let track = factory.videoTrack(with: source, trackId: "srv-video")
            _ = pc.add(track, streamIds: ["srv"])
            state.lock.withLock {
                state.videoPeer = pc
                state.hasSetRemoteVideoAnswer = false
                state.pendingVideoCandidates.removeAll()
            }
        }

        pc.offer(for: constraints) { [weak self] offer, _ in
            guard let self, let offer else { return }
            pc.setLocalDescription(offer) { [weak self] _ in
                guard let self else { return }
                self.sendJSON([
                    "janus": "event",
                    "sender": handleID,
                    "jsep": ["type": "offer", "sdp": offer.sdp],
                ], on: conn)
            }
        }
    }

    private func applyRemoteAnswer(sdp: String, isAudio: Bool) {
        let (pc, pending) = state.lock.withLock { () -> (RTCPeerConnection?, [RTCIceCandidate]) in
            if isAudio {
                return (state.audioPeer, [])
            } else {
                return (state.videoPeer, [])
            }
        }
        _ = pending
        guard let pc else { return }
        let desc = RTCSessionDescription(type: .answer, sdp: sdp)
        pc.setRemoteDescription(desc) { [weak self] _ in
            guard let self else { return }
            let queued = self.state.lock.withLock { () -> [RTCIceCandidate] in
                if isAudio {
                    self.state.hasSetRemoteAudioAnswer = true
                    let q = self.state.pendingAudioCandidates
                    self.state.pendingAudioCandidates.removeAll()
                    return q
                } else {
                    self.state.hasSetRemoteVideoAnswer = true
                    let q = self.state.pendingVideoCandidates
                    self.state.pendingVideoCandidates.removeAll()
                    return q
                }
            }
            for candidate in queued {
                pc.add(candidate) { _ in }
            }
        }
    }

    private func addRemoteCandidate(_ candidate: RTCIceCandidate, isAudio: Bool) {
        let (pc, ready) = state.lock.withLock { () -> (RTCPeerConnection?, Bool) in
            if isAudio {
                if !state.hasSetRemoteAudioAnswer {
                    state.pendingAudioCandidates.append(candidate)
                    return (nil, false)
                }
                return (state.audioPeer, true)
            } else {
                if !state.hasSetRemoteVideoAnswer {
                    state.pendingVideoCandidates.append(candidate)
                    return (nil, false)
                }
                return (state.videoPeer, true)
            }
        }
        if ready, let pc {
            pc.add(candidate) { _ in }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let (conn, handleID) = state.lock.withLock { () -> (NWConnection?, Int) in
            let isAudio = (state.audioPeer === peerConnection)
            return (state.connections.last, isAudio ? (state.currentAudioHandleID ?? 301) : 200)
        }
        guard let conn else { return }
        sendJSON([
            "janus": "trickle",
            "sender": handleID,
            "candidate": [
                "candidate": candidate.sdp,
                "sdpMid": candidate.sdpMid ?? "0",
                "sdpMLineIndex": Int(candidate.sdpMLineIndex),
            ],
        ], on: conn)
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

@Suite(.serialized)
struct AudioSignalingAndRecoveryTests {
    @MainActor
    private func waitUntil(timeout: Duration = .seconds(5), _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor
    func setRemoteDescriptionFailureDoesNotSendAnswerAndAudioFailurePreservesVideo() async throws {
        let identity = try makeLoopbackTLSIdentity()

        // 1. Video offer invalid -> no "start" answer sent and connectFailureMessage is populated.
        do {
            let server = try #require(await LoopbackJanusServer(offerMode: .badVideo, identity: identity))
            defer { server.stop() }
            let port = Int(try #require(server.port))

            let suite = "Overlook.BadVideoSDP.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }

            let device = KVMDevice(id: "bad-video", name: "BadVideo", host: "127.0.0.1", port: port, type: .glinetComet, authToken: "", capabilities: [])
            let rtc = WebRTCManager(audioDefaults: defaults, requestMicrophoneAccess: { false })
            defer { rtc.disconnect(endingSession: true) }

            try await rtc.connect(to: device)
            let failed = await waitUntil { rtc.connectFailureMessage != nil && rtc.peerConnection == nil }
            #expect(failed)
            #expect(!server.startHandleIDs.contains(200))
        }

        // 2. Video offer valid, audio offer invalid -> audio fails without sending audio "start" or dropping video.
        do {
            let server = try #require(await LoopbackJanusServer(offerMode: .validVideoAndBadAudio, identity: identity))
            defer { server.stop() }
            let port = Int(try #require(server.port))

            let suite = "Overlook.BadAudioSDP.\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }

            let device = KVMDevice(id: "bad-audio", name: "BadAudio", host: "127.0.0.1", port: port, type: .glinetComet, authToken: "", capabilities: [])
            ConnectionAudioPreferences(playback: true, microphone: false, volume: 1.0).save(for: device, in: defaults)

            let rtc = WebRTCManager(audioDefaults: defaults, requestMicrophoneAccess: { false })
            defer { rtc.disconnect(endingSession: true) }

            try await rtc.connect(to: device)
            let settled = await waitUntil {
                rtc.isConnected && rtc.audioTelemetry.audioIceState == "failed" && rtc.audioNotice != nil
            }
            #expect(settled)
            #expect(rtc.peerConnection != nil)
            #expect(rtc.isConnected)
            #expect(!rtc.audioEnabled)
            #expect(!rtc.micEnabled)
            #expect(rtc.audioPeerConnection == nil)
            #expect(server.startHandleIDs.contains(200))
            #expect(!server.startHandleIDs.contains(where: { $0 >= 300 }))
        }
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor
    func scopedAudioIceRecoveryPreservesVideoAndDisconnectCancelsRecovery() async throws {
        let identity = try makeLoopbackTLSIdentity()
        let server = try #require(await LoopbackJanusServer(offerMode: .validVideoAndValidAudio, identity: identity))
        defer { server.stop() }
        let port = Int(try #require(server.port))

        let suite = "Overlook.ScopedAudioICE.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let device = KVMDevice(id: "scoped-audio", name: "ScopedAudio", host: "127.0.0.1", port: port, type: .glinetComet, authToken: "", capabilities: [])
        ConnectionAudioPreferences(playback: true, microphone: false, volume: 0.9).save(for: device, in: defaults)

        let rtc = WebRTCManager(audioDefaults: defaults, requestMicrophoneAccess: { false })
        defer { rtc.disconnect(endingSession: true) }

        try await rtc.connect(to: device)
        let connected = await waitUntil {
            rtc.isConnected
                && rtc.peerConnection != nil
                && rtc.audioPeerConnection != nil
                && rtc.audioEnabled
                && server.startHandleIDs.contains(where: { $0 >= 300 })
                && rtc.audioTelemetry.audioIceState == "connected"
        }
        #expect(connected)

        let videoPC = rtc.peerConnection
        let initialAudioPC = rtc.audioPeerConnection
        let initialStartCount = server.startHandleIDs.filter { $0 >= 300 }.count
        #expect(initialStartCount == 1)

        // Simulate audio ICE disconnect then immediate recovery before timer fires.
        rtc.handleAudioIceConnectionStateChange(.disconnected)
        #expect(rtc.audioTelemetry.audioIceState == "disconnected")
        #expect(rtc.isConnected)
        #expect(rtc.peerConnection === videoPC)
        #expect(rtc.audioRecoveryTask != nil)
        #expect(rtc.audioRecoveryAttempt == 1)

        rtc.handleAudioIceConnectionStateChange(.connected)
        #expect(rtc.audioTelemetry.audioIceState == "connected")
        #expect(rtc.audioRecoveryTask == nil)
        #expect(rtc.audioRecoveryAttempt == 0)

        // Simulate persistent audio ICE failure and wait past the 1s backoff timer so
        // scheduleAudioRecovery() actually executes configureAudio(cancelPendingRecovery: false)
        // without self-cancelling, creating a new audio handle & PeerConnection while keeping video untouched.
        rtc.handleAudioIceConnectionStateChange(.failed)
        #expect(rtc.audioTelemetry.audioIceState == "failed")
        #expect(rtc.isConnected)
        #expect(rtc.peerConnection === videoPC)
        #expect(rtc.audioRecoveryTask != nil)
        #expect(rtc.audioRecoveryAttempt == 1)

        let recovered = await waitUntil(timeout: .seconds(5)) {
            server.audioWatchHandles.count >= 2
                && server.startHandleIDs.filter({ $0 >= 300 }).count >= 2
                && rtc.audioPeerConnection != nil
                && rtc.audioPeerConnection !== initialAudioPC
                && rtc.audioTelemetry.audioIceState == "connected"
                && rtc.audioRecoveryAttempt == 0
        }
        #expect(recovered)
        #expect(rtc.isConnected)
        #expect(rtc.peerConnection === videoPC)
        #expect(rtc.audioEnabled)
        #expect(server.attachedHandleIDs.filter { $0 >= 300 }.count >= 2)

        // Manual disconnect cancels any newly scheduled recovery and cleans up both peers + telemetry.
        rtc.handleAudioIceConnectionStateChange(.failed)
        #expect(rtc.audioRecoveryTask != nil)
        rtc.disconnect(endingSession: true)
        #expect(rtc.audioRecoveryTask == nil)
        #expect(rtc.audioRecoveryAttempt == 0)
        #expect(rtc.audioPeerConnection == nil)
        #expect(rtc.peerConnection == nil)
        #expect(!rtc.isConnected)
        #expect(rtc.audioTelemetry == AudioPipelineTelemetry())
    }
}
#endif

// MARK: - iOS / visionOS Bluetooth HFP Routing Policy

#if os(iOS) || os(visionOS)
import AVFoundation

@Suite
struct WebRTCAudioRoutingBluetoothHFPTests {
    @Test
    func bluetoothHFPActivationRules() {
        // 1. Playback -> mic transition with empty available inputs must NOT spuriously enable HFP.
        #expect(!WebRTCAudioRouting.shouldEnableBluetoothHFP(
            activePreferredInputPortType: nil,
            availableInputPortTypes: []
        ))
        #expect(!WebRTCAudioRouting.shouldEnableBluetoothHFP(
            activePreferredInputPortType: .builtInMic,
            availableInputPortTypes: []
        ))

        // 2. Explicit .bluetoothHFP preferred input enables HFP even when non-BT inputs exist.
        #expect(WebRTCAudioRouting.shouldEnableBluetoothHFP(
            activePreferredInputPortType: .bluetoothHFP,
            availableInputPortTypes: [.builtInMic, .bluetoothHFP]
        ))
        #expect(WebRTCAudioRouting.shouldEnableBluetoothHFP(
            activePreferredInputPortType: .bluetoothHFP,
            availableInputPortTypes: []
        ))

        // 3. Only .bluetoothHFP available enables HFP when no preferred input is set.
        #expect(WebRTCAudioRouting.shouldEnableBluetoothHFP(
            activePreferredInputPortType: nil,
            availableInputPortTypes: [.bluetoothHFP]
        ))

        // 4. Mixed inputs with no preferred input must keep HFP disabled (protect AirPods H2 A2DP).
        #expect(!WebRTCAudioRouting.shouldEnableBluetoothHFP(
            activePreferredInputPortType: nil,
            availableInputPortTypes: [.builtInMic, .bluetoothHFP]
        ))
    }
}
#endif

// MARK: - AUSoundIsolationProcessor & Noise Cancellation Constraints

@Suite
struct AUSoundIsolationProcessorTests {
    @Test(arguments: [
        AUSoundIsolationProcessor.SoundType.voice,
        AUSoundIsolationProcessor.SoundType.highQualityVoice,
    ])
    func initializesAndProcesses48kHzFramesWithPositiveLatency(soundType: AUSoundIsolationProcessor.SoundType) throws {
        let processor = try AUSoundIsolationProcessor(soundType: soundType, sampleRate: 48_000)
        defer { processor.releaseResources() }

        #expect(!processor.isBypassed)
        #expect(processor.reportedLatencyMs > 0)

        let frameCount = 480 // 10 ms at 48 kHz
        let totalFrames = 120 // 1.2 s so AU pipeline flushes past its initial latency
        var input = [Float](repeating: 0, count: frameCount)
        var output = [Float](repeating: 0, count: frameCount)
        var peakOutput: Float = 0

        for frameIdx in 0..<totalFrames {
            let baseSample = frameIdx * frameCount
            for i in 0..<frameCount {
                let t = Double(baseSample + i) / 48_000.0
                // Speech-like harmonic stack so voice isolation treats it as active voice.
                let fundamental = sin(2.0 * .pi * 180.0 * t)
                let h2 = 0.5 * sin(2.0 * .pi * 360.0 * t)
                let h3 = 0.25 * sin(2.0 * .pi * 540.0 * t)
                let h4 = 0.15 * sin(2.0 * .pi * 900.0 * t)
                input[i] = Float(0.25 * (fundamental + h2 + h3 + h4))
            }

            let status = input.withUnsafeBufferPointer { src in
                output.withUnsafeMutableBufferPointer { dst in
                    processor.process(samples: src.baseAddress!, into: dst.baseAddress!, count: frameCount)
                }
            }
            #expect(status == noErr)
            #expect(processor.lastRenderStatus == noErr)
            for sample in output {
                #expect(sample.isFinite)
                let magnitude = abs(sample)
                if magnitude > peakOutput { peakOutput = magnitude }
            }
        }

        #expect(peakOutput > 0.001)
    }

    @Test
    func bypassesCleanlyAtNon48kHzSampleRate() throws {
        let processor = try AUSoundIsolationProcessor(soundType: .voice, sampleRate: 16_000)
        defer { processor.releaseResources() }

        #expect(processor.isBypassed)
        #expect(processor.reportedLatencyMs == 0)

        let input: [Float] = (0..<160).map { Float(sin(Double($0) * 0.1)) * 0.25 }
        var output = [Float](repeating: 0, count: input.count)
        let status = input.withUnsafeBufferPointer { src in
            output.withUnsafeMutableBufferPointer { dst in
                processor.process(samples: src.baseAddress!, into: dst.baseAddress!, count: input.count)
            }
        }
        #expect(status == noErr)
        #expect(output == input)
    }

    @Test(arguments: MicrophoneNoiseCancellationMode.allCases)
    @MainActor
    func googNoiseSuppressionConstraintMatchesMode(mode: MicrophoneNoiseCancellationMode) {
        let constraints = WebRTCManager.microphoneAudioOptionalConstraints(for: mode)
        let expected = mode == .webrtcNS ? "true" : "false"
        #expect(constraints["googNoiseSuppression"] == expected)
    }
}
#endif
