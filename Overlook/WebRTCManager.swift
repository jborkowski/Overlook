import Foundation
#if canImport(CoreVideo)
import CoreVideo
#endif
#if os(macOS)
import AppKit
import CoreAudio
#elseif os(iOS)
import UIKit
#endif
import QuartzCore
#if canImport(WebRTC)
@preconcurrency import WebRTC
#endif
#if canImport(AVFoundation)
import AVFoundation
#endif
import Network
import Observation
import Synchronization

struct InputEvent: Codable, Sendable {
    let type: String
    let data: [String: JSONValue]
    
    enum CodingKeys: String, CodingKey {
        case type
        case data
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        try container.encode(data, forKey: .data)
    }
    
    init(type: String, data: [String: JSONValue]) {
        self.type = type
        self.data = data
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decode(String.self, forKey: .type)
        data = try container.decode([String: JSONValue].self, forKey: .data)
    }
}

#if canImport(WebRTC)
private struct SendableBox<T>: @unchecked Sendable {
    let value: T
}

private struct StreamHealthState: Sendable {
    var lastVideoFrameTime: CFTimeInterval?
    var fpsWindowStartTime: CFTimeInterval = 0
    var fpsFrameCount: Int = 0
    var lastFpsPublishTime: CFTimeInterval = 0
    var lastPublishedFps: Double?
    var statsPollingEnabled: Bool = false
    var isVideoRenderingPaused: Bool = false
    var isFrameCaptureEnabled: Bool = false
    var lastFrameCaptureTime: CFTimeInterval = 0
    var currentFrameBox: SendableBox<CVPixelBuffer>?
    var ocrFrameSequence: UInt64 = 0

    mutating func reset() {
        lastVideoFrameTime = nil
        fpsWindowStartTime = 0
        fpsFrameCount = 0
        lastFpsPublishTime = 0
        lastPublishedFps = nil
        currentFrameBox = nil
    }
}

private struct InboundRTPTracker {
    var lastBytesReceived: Int64?
    var lastBytesTimestamp: TimeInterval?
    var lastJitterBufferDelaySeconds: Double?
    var lastJitterBufferEmittedCount: Double?

    mutating func reset() {
        lastBytesReceived = nil
        lastBytesTimestamp = nil
        lastJitterBufferDelaySeconds = nil
        lastJitterBufferEmittedCount = nil
    }
}

private struct InboundRTPStats {
    let kbps: Int?
    let playoutDelayMs: Int?
    let jitterMs: Int?
    let decodeMs: Int?
    let packetsLost: Int?
    let roundTripTimeMs: Int?
    let codec: String?
    let decoderImplementation: String?
}

@Observable
@MainActor
class WebRTCManager: NSObject {
#if os(macOS)
    typealias VideoRendererView = NSView & RTCVideoRenderer
#else
    typealias VideoRendererView = UIView & RTCVideoRenderer
#endif
    var videoView: VideoRendererView?
    var isConnected = false
    var latency: Int = 0
    // OCR reads these on demand without triggering SwiftUI body invalidation.
    var currentFrame: CVPixelBuffer? {
        streamHealthState.withLock { $0.currentFrameBox?.value }
    }
    var ocrFrameSequence: UInt64 {
        streamHealthState.withLock { $0.ocrFrameSequence }
    }
    var videoSize: CGSize?
    var inboundVideoKbps: Int?
    var inboundFps: Double?
    var inboundVideoPlayoutDelayMs: Int?
    var inboundVideoJitterMs: Int?
    var inboundVideoDecodeMs: Int?
    var inboundVideoCodec: String?
    var inboundVideoDecoder: String?
    var inboundVideoPacketsLost: Int?
    var iceCurrentRoundTripTimeMs: Int?
    var inboundAudioKbps: Int?
    var inboundAudioPlayoutDelayMs: Int?
    var inboundAudioJitterMs: Int?
    var inboundAudioPacketsLost: Int?
    var audioIceCurrentRoundTripTimeMs: Int?
    private(set) var audioEnabled = false
    private(set) var micEnabled = false
    private(set) var updatingAudio = false
    private(set) var audioNotice: String?
    private var audioSettings: ConnectionAudioSettings
    private var preferredAudio: ConnectionAudioPreferences { audioPreferences(for: lastConnectedDevice) }
    var playbackVolume: Double {
        get { audioPreferences(for: lastConnectedDevice).volume }
        set { setPlaybackVolume(newValue, for: lastConnectedDevice) }
    }
    @ObservationIgnored private let audioDefaults: UserDefaults
    @ObservationIgnored private var streamGeneration = UUID()
    var isConnecting = false
    var hasEverConnectedToStream = false
    var isStreamStalled = false
    private(set) var isStreamPausedForBackground = false
    private(set) var signalingLost = false
    var lastDisconnectReason: String?
    var lastVideoFrameAgeSeconds: Int?
    /// Set when the last connect attempt failed before any video arrived; shown in place of the video.
    var connectFailureMessage: String?

    @ObservationIgnored private var peerConnection: RTCPeerConnection?
    @ObservationIgnored private var audioPeerConnection: RTCPeerConnection?
    @ObservationIgnored private var videoTrack: RTCVideoTrack?
    @ObservationIgnored private var isVideoViewAttached = false
    @ObservationIgnored private var isVideoRenderingPaused = false
    @ObservationIgnored private var statsPollingEnabled = false
    @ObservationIgnored private var statsPollInterval: TimeInterval = 2.0
    @ObservationIgnored private var localAudioTrack: RTCAudioTrack?
    @ObservationIgnored private var localAudioSender: RTCRtpSender?
    @ObservationIgnored private var factory: RTCPeerConnectionFactory?
    @ObservationIgnored private var connectionTimer: Timer?

    @ObservationIgnored private var lastConnectedDevice: KVMDevice?

#if os(macOS)
    @ObservationIgnored private var configuredAudioDeviceUIDs: (input: String, output: String)?
    @ObservationIgnored private var customAudioDevice: WebRTCAudioDevice?
    @ObservationIgnored private let audioDevicesListenerQueue = DispatchQueue(label: "com.overlook.audio-device-change")
    @ObservationIgnored private var audioDevicesListenerBlock: AudioObjectPropertyListenerBlock?
    @ObservationIgnored private var audioDeviceChangeDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var isAutoReconnectInProgress: Bool = false
    @ObservationIgnored private var lastAutoReconnectAt: Date?
    @ObservationIgnored private let audioInputDeviceUIDDefaultsKey = "overlook.audio.inputDeviceUID"
    @ObservationIgnored private let audioOutputDeviceUIDDefaultsKey = "overlook.audio.outputDeviceUID"
#endif

    @ObservationIgnored private var videoRTPTracker = InboundRTPTracker()
    @ObservationIgnored private var audioRTPTracker = InboundRTPTracker()

    @ObservationIgnored nonisolated private let streamHealthState = Mutex(StreamHealthState())
    @ObservationIgnored private var connectedIceTime: CFTimeInterval?
    @ObservationIgnored private var streamHealthTimer: Timer?

    @ObservationIgnored private let streamStallThresholdSeconds: CFTimeInterval = 3.0
    @ObservationIgnored private let initialFrameTimeoutSeconds: CFTimeInterval = 5.0
    
    @ObservationIgnored private var signalingSession: URLSession?
    @ObservationIgnored private var webSocketTask: URLSessionWebSocketTask?

    @ObservationIgnored private var janusSessionId: Int?
    @ObservationIgnored private var janusHandleId: Int?
    @ObservationIgnored private var janusAudioHandleId: Int?
    @ObservationIgnored private var janusKeepAliveTimer: Timer?
    @ObservationIgnored private var janusWaiters: [String: CheckedContinuation<SendableBox<[String: Any]>, Error>] = [:]
    
    @ObservationIgnored private let makeVideoView: @MainActor () -> VideoRendererView?
    @ObservationIgnored private let requestMicrophoneAccess: () async -> Bool

    override convenience init() {
        self.init(makeVideoView: { nil })
    }

    convenience init(makeVideoView: @escaping @MainActor () -> VideoRendererView?) {
        self.init(makeVideoView: makeVideoView, requestMicrophoneAccess: Self.ensureMicrophoneAccess)
    }

    init(
        audioDefaults: UserDefaults = .standard,
        makeVideoView: @escaping @MainActor () -> VideoRendererView? = { nil },
        requestMicrophoneAccess: @escaping () async -> Bool
    ) {
        self.audioDefaults = audioDefaults
        self.audioSettings = ConnectionAudioSettings(defaults: audioDefaults)
        self.makeVideoView = makeVideoView
        self.requestMicrophoneAccess = requestMicrophoneAccess
        super.init()
    }

    isolated deinit {
        signalingSession?.invalidateAndCancel()
        signalingSession = nil
#if os(macOS)
        stopAudioDeviceChangeMonitoring()
#elseif os(iOS)
        clearAudioPeer()
#endif
    }

    private func setLastVideoFrameTime(_ time: CFTimeInterval?) {
        streamHealthState.withLock { $0.lastVideoFrameTime = time }
    }

    private func getLastVideoFrameTime() -> CFTimeInterval? {
        streamHealthState.withLock { $0.lastVideoFrameTime }
    }
    
    private func setupWebRTC() {
#if os(iOS)
        if factory == nil {
            // Keep the native audio unit off until playback or a permitted mic is requested.
            RTCAudioSession.sharedInstance().useManualAudio = true
            factory = RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: RTCDefaultVideoDecoderFactory())
        }
#elseif os(macOS)
        let inputUID = audioDefaults.string(forKey: audioInputDeviceUIDDefaultsKey) ?? ""
        let outputUID = audioDefaults.string(forKey: audioOutputDeviceUIDDefaultsKey) ?? ""

        if factory == nil || configuredAudioDeviceUIDs?.input != inputUID || configuredAudioDeviceUIDs?.output != outputUID {
            let useCustomAudioDevice = !(inputUID.isEmpty && outputUID.isEmpty)
            let audioDevice: WebRTCAudioDevice? = useCustomAudioDevice
                ? WebRTCAudioDevice(inputDeviceUID: inputUID, outputDeviceUID: outputUID)
                : nil
            customAudioDevice = audioDevice
            factory = WebRTCFactoryBuilder.makeFactory(with: audioDevice)
            configuredAudioDeviceUIDs = (inputUID, outputUID)
        }

#endif
        if videoView == nil {
            videoView = makeVideoView()
        }
    }

#if os(macOS)
    private func startAudioDeviceChangeMonitoring() {
        guard audioDevicesListenerBlock == nil else { return }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self else { return }
            Task { @MainActor in
                self.handleAudioDevicesChanged()
            }
        }

        audioDevicesListenerBlock = block
        _ = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            audioDevicesListenerQueue,
            block
        )
    }

    private func stopAudioDeviceChangeMonitoring() {
        guard let block = audioDevicesListenerBlock else { return }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        _ = AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            audioDevicesListenerQueue,
            block
        )

        audioDevicesListenerBlock = nil
        audioDeviceChangeDebounceTask?.cancel()
        audioDeviceChangeDebounceTask = nil
    }

    private func shouldAutoReconnectForMissingSelectedDevices() -> Bool {
        guard peerConnection != nil else { return false }

        let inputUID = audioDefaults.string(forKey: audioInputDeviceUIDDefaultsKey) ?? ""
        let outputUID = audioDefaults.string(forKey: audioOutputDeviceUIDDefaultsKey) ?? ""

        let selectedInputMissing = !inputUID.isEmpty && CoreAudioDevices.deviceID(forUID: inputUID) == nil
        let selectedOutputMissing = !outputUID.isEmpty && CoreAudioDevices.deviceID(forUID: outputUID) == nil

        let inputRelevant = micEnabled
        let outputRelevant = audioEnabled

        if selectedInputMissing && inputRelevant { return true }
        if selectedOutputMissing && outputRelevant { return true }
        return false
    }

    private func handleAudioDevicesChanged() {
        guard shouldAutoReconnectForMissingSelectedDevices() else { return }
        guard peerConnection != nil else { return }
        guard lastConnectedDevice != nil else { return }

        audioDeviceChangeDebounceTask?.cancel()
        audioDeviceChangeDebounceTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 800_000_000) } catch { return }
            self?.autoReconnectIfStillNeeded()
        }
    }

    private func autoReconnectIfStillNeeded() {
        guard isAutoReconnectInProgress == false else { return }
        guard let device = lastConnectedDevice else { return }
        guard shouldAutoReconnectForMissingSelectedDevices() else { return }

        let now = Date()
        if let last = lastAutoReconnectAt, now.timeIntervalSince(last) < 3.0 {
            return
        }
        lastAutoReconnectAt = now

        isAutoReconnectInProgress = true
        let generation = streamGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isAutoReconnectInProgress = false }
            guard self.streamGeneration == generation else { return }
            await self.reconnect(to: device)
        }
    }
#endif

    func connect(to device: KVMDevice, turnCredentials: GLKVMTurnCredentials? = nil) async throws {
        isStreamPausedForBackground = false
        if peerConnection != nil || webSocketTask != nil { disconnect() }
        let generation = streamGeneration
        selectAudioDevice(device)
        lastConnectedDevice = device
        audioNotice = nil
        setupWebRTC()
#if os(macOS)
        startAudioDeviceChangeMonitoring()
#endif

        guard let factory = factory else {
            throw WebRTCError.factoryNotInitialized
        }

        isConnecting = true
        isStreamStalled = false
        lastDisconnectReason = nil
        lastVideoFrameAgeSeconds = nil
        connectFailureMessage = nil
        setLastVideoFrameTime(nil)
        connectedIceTime = nil
        hasEverConnectedToStream = false

        do {
            // Create peer connection
            let configuration = RTCConfiguration()
            if let turn = turnCredentials, !turn.uris.isEmpty {
                configuration.iceServers = [
                    RTCIceServer(urlStrings: turn.uris, username: turn.username, credential: turn.password)
                ]
            } else {
                configuration.iceServers = []
            }
            configuration.sdpSemantics = .unifiedPlan
            
            let constraints = RTCMediaConstraints(
                mandatoryConstraints: nil,
                optionalConstraints: ["OfferToReceiveVideo": "true"]
            )
            
            peerConnection = factory.peerConnection(
                with: configuration,
                constraints: constraints,
                delegate: self
            )

            // Connect to signaling server
            try await connectToSignalingServer(device: device)

            guard streamGeneration == generation else { throw CancellationError() }
            if statsPollingEnabled {
                startLatencyMonitoring()
            }
        } catch {
            guard streamGeneration == generation else { throw CancellationError() }
            let reason = "Connect failed: \(String(describing: error))"
            disconnect()
            lastDisconnectReason = reason
            connectFailureMessage = WebRTCError.connectFailureMessage(for: error)
            throw error
        }
    }

    func reconnect(to device: KVMDevice, turnCredentials: GLKVMTurnCredentials? = nil) async {
        disconnect()
        do {
            try await connect(to: device, turnCredentials: turnCredentials)
        } catch is CancellationError {
            return
        } catch {
            isConnecting = false
            lastDisconnectReason = "Reconnect failed: \(String(describing: error))"
        }
    }

    func setFrameCaptureEnabled(_ enabled: Bool) {
        streamHealthState.withLock { state in
            state.isFrameCaptureEnabled = enabled
            if !enabled {
                state.currentFrameBox = nil
            }
        }
    }

    func setStatsPollingEnabled(_ enabled: Bool) {
        guard statsPollingEnabled != enabled else { return }
        statsPollingEnabled = enabled
        streamHealthState.withLock { state in
            state.statsPollingEnabled = enabled
            if enabled {
                state.fpsWindowStartTime = 0
                state.fpsFrameCount = 0
                state.lastFpsPublishTime = 0
                state.lastPublishedFps = nil
            }
        }
        if enabled, peerConnection != nil {
            startLatencyMonitoring()
        } else {
            stopLatencyMonitoring()
        }
    }

    func setStatsPollInterval(_ interval: TimeInterval) {
        guard abs(statsPollInterval - interval) > 0.01 else { return }
        statsPollInterval = interval
        if statsPollingEnabled && peerConnection != nil {
            startLatencyMonitoring()
        }
    }

    func setVideoRenderingPaused(_ paused: Bool) {
        guard isVideoRenderingPaused != paused else { return }
        isVideoRenderingPaused = paused
        streamHealthState.withLock { state in
            state.isVideoRenderingPaused = paused
            if !paused {
                state.fpsWindowStartTime = 0
                state.fpsFrameCount = 0
                state.lastFpsPublishTime = 0
                state.lastPublishedFps = nil
                if state.lastVideoFrameTime != nil {
                    state.lastVideoFrameTime = CACurrentMediaTime()
                }
            }
        }
        updateVideoViewAttachment()
        if paused {
            stopStreamHealthMonitoring()
        } else {
            connectedIceTime = CACurrentMediaTime()
            setIfChanged(\.isStreamStalled, to: false)
            setIfChanged(\.lastDisconnectReason, to: nil)
            setIfChanged(\.lastVideoFrameAgeSeconds, to: nil)
            if isConnected && !isStreamPausedForBackground {
                startStreamHealthMonitoring()
            }
        }
    }

    private func updateVideoViewAttachment() {
        guard let videoTrack, let videoView else {
            isVideoViewAttached = false
            return
        }
        if isVideoRenderingPaused {
#if os(iOS)
            detachIOSVideoRenderers()
#elseif os(macOS)
            if isVideoViewAttached {
                videoTrack.remove(videoView)
                isVideoViewAttached = false
            }
#endif
        } else if !isVideoViewAttached {
            videoTrack.add(videoView)
#if os(iOS)
            videoTrack.add(self)
#elseif os(macOS)
            videoView.needsLayout = true
            videoView.needsDisplay = true
#endif
            isVideoViewAttached = true
        }
    }

#if os(iOS)
    private func detachIOSVideoRenderers() {
        guard isVideoViewAttached, let videoTrack else { return }
        if let videoView { videoTrack.remove(videoView) }
        videoTrack.remove(self)
        isVideoViewAttached = false
    }
#endif

    private func connectToSignalingServer(device: KVMDevice) async throws {
        guard let rawURL = URL(string: device.webRTCURL) else {
            throw WebRTCError.invalidSignalingURL
        }

        let url = normalizedWebSocketURL(rawURL)
        print("WebRTC signaling connect: \(url.absoluteString)")

        let config = URLSessionConfiguration.default
        // Checks the device's certificate against its pin before the token cookie is sent.
        let trustDelegate = DeviceTLSDelegate(host: device.host, port: device.port)
        signalingSession?.invalidateAndCancel()
        signalingSession = nil
        let session = URLSession(configuration: config, delegate: trustDelegate, delegateQueue: nil)
        signalingSession = session

        var request = URLRequest(url: url)
        if !device.authToken.isEmpty {
            request.setValue("auth_token=\(device.authToken)", forHTTPHeaderField: "Cookie")
        }
        request.setValue(device.originURL, forHTTPHeaderField: "Origin")
        request.setValue("janus-protocol", forHTTPHeaderField: "Sec-WebSocket-Protocol")

        let socket = session.webSocketTask(with: request)
        webSocketTask = socket
        socket.resume()
        Task { await listenForSignalingMessages(on: socket) }

        // Janus session setup
        let createTransaction = makeJanusTransaction()
        let createResponse: [String: Any]
        do {
            createResponse = try await requestJanus([
                "janus": "create",
                "transaction": createTransaction,
            ])

        } catch {
            if let mismatch = trustDelegate.mismatch {
                throw mismatch
            }
            // The first send fails if the WebSocket handshake was refused; report the HTTP status then.
            if let response = webSocketTask?.response as? HTTPURLResponse, response.statusCode != 101 {
                throw WebRTCError.signalingRejected(statusCode: response.statusCode)
            }
            throw error
        }
        guard socket === webSocketTask else { throw CancellationError() }
        guard let data = createResponse["data"] as? [String: Any],
              let sessionId = data["id"] as? Int else {
            throw WebRTCError.signalingConnectionLost
        }
        janusSessionId = sessionId

        let attachTransaction = makeJanusTransaction()
        let attachResponse = try await requestJanus([
            "janus": "attach",
            "plugin": "janus.plugin.ustreamer",
            "opaque_id": "oid-\(UUID().uuidString)",
            "transaction": attachTransaction,
            "session_id": sessionId,
        ])

        guard socket === webSocketTask else { throw CancellationError() }
        guard let attachData = attachResponse["data"] as? [String: Any],
              let handleId = attachData["id"] as? Int else {
            throw WebRTCError.signalingConnectionLost
        }
        janusHandleId = handleId

        // Video handle always requests video-only to avoid A/V sync causing video buffering.
        let watchTransaction = makeJanusTransaction()
        try await sendJanusMessage([
            "janus": "message",
            "body": [
                "request": "watch",
                "params": [
                    "orientation": 0,
                    "audio": false,
                    "video": true,
                    "mic": false,
                    "camera": false,
                ],
            ],
            "transaction": watchTransaction,
            "session_id": sessionId,
            "handle_id": handleId,
        ])

        guard socket === webSocketTask else { throw CancellationError() }
        if preferredAudio.playback || preferredAudio.microphone {
            updatingAudio = true
            defer { if socket === webSocketTask { updatingAudio = false } }
            do {
                try await configureAudio(for: device)
            } catch {
                guard socket === webSocketTask else { throw CancellationError() }
                audioFailed(error)
            }
        }
        guard socket === webSocketTask else { throw CancellationError() }
        startJanusKeepAlive()
    }

    private func isAudioTarget(_ device: KVMDevice) -> Bool {
        lastConnectedDevice?.matches(host: device.host, port: device.port) == true
    }

    func selectAudioDevice(_ device: KVMDevice?) {
        guard let device, audioSettings.hasPendingChanges else { return }
        audioSettings.select(device)
    }

    func audioPreferences(for device: KVMDevice?) -> ConnectionAudioPreferences {
        audioSettings.preferences(for: device)
    }

    func setPlaybackVolume(_ value: Double, for device: KVMDevice?) {
        guard value.isFinite else { return }
        audioSettings.update(for: device, volume: value)
        guard let device, isAudioTarget(device) else { return }
        let preferences = audioPreferences(for: device)
        for receiver in audioPeerConnection?.receivers ?? [] {
            (receiver.track as? RTCAudioTrack)?.source.volume = preferences.volume
        }
    }

    func setAudio(microphone: Bool, enabled: Bool, for target: KVMDevice? = nil) async {
        let device = target ?? lastConnectedDevice
        let current = device.map(isAudioTarget) ?? false
        guard !current || !updatingAudio else { return }
        if microphone {
            audioSettings.update(for: device, microphone: enabled)
        } else {
            audioSettings.update(for: device, playback: enabled)
        }
        guard current, let device else { return }
        let generation = streamGeneration
        updatingAudio = true
        defer { if generation == streamGeneration { updatingAudio = false } }
        audioNotice = nil
        if microphone && !enabled {
            localAudioTrack?.isEnabled = false
            micEnabled = false
        } else if !microphone && !enabled {
            audioEnabled = false
            for receiver in audioPeerConnection?.receivers ?? [] {
                receiver.track?.isEnabled = false
            }
        }
        guard janusSessionId != nil, janusHandleId != nil, !isConnecting else { return }
        do {
            try await configureAudio(for: device)
        } catch {
            if generation == streamGeneration { audioFailed(error) }
        }
    }

    private func audioFailed(_ error: Error) {
        clearAudioPeer()
        audioEnabled = false
        micEnabled = false
        audioNotice = "Audio could not start. \(error.localizedDescription)"
    }

    private func clearAudioPeer() {
#if os(iOS)
        if audioPeerConnection != nil {
            RTCAudioSession.sharedInstance().isAudioEnabled = false
        }
#endif
        localAudioTrack?.isEnabled = false
        localAudioSender = nil
        localAudioTrack = nil
        audioPeerConnection?.close()
        audioPeerConnection = nil
    }

#if os(iOS)
    private func enableNativeAudio() {
        // WebRTC owns activation, interruptions, and route changes for its native audio unit.
        let configuration = RTCAudioSessionConfiguration()
        if micEnabled {
            configuration.categoryOptions.insert(.defaultToSpeaker)
        } else {
            configuration.mode = AVAudioSession.Mode.default.rawValue
            configuration.categoryOptions = [.defaultToSpeaker, .allowBluetoothA2DP]
        }
        RTCAudioSessionConfiguration.setWebRTC(configuration)
        RTCAudioSession.sharedInstance().isAudioEnabled = true
    }
#endif

    private func configureAudio(for device: KVMDevice) async throws {
        guard let session = janusSessionId, let video = peerConnection, let factory else { return }
        let previousHandle = janusAudioHandleId
        janusAudioHandleId = nil
        clearAudioPeer()
        micEnabled = false
        audioEnabled = false
        if let previousHandle {
            try await sendJanusMessage(["janus": "detach", "transaction": makeJanusTransaction(),
                                        "session_id": session, "handle_id": previousHandle])
        }
        guard peerConnection === video, janusSessionId == session, !isStreamPausedForBackground else { throw CancellationError() }
        if preferredAudio.microphone {
            let granted = await requestMicrophoneAccess()
            guard peerConnection === video, janusSessionId == session, !isStreamPausedForBackground else { throw CancellationError() }
            if !granted {
                audioSettings.update(for: device, microphone: false)
#if os(iOS)
                audioNotice = "Allow Overlook in Settings → Privacy & Security → Microphone to share your microphone."
#else
                audioNotice = "Allow Overlook in System Settings → Privacy & Security → Microphone to share your microphone."
#endif
            }
        }
        audioEnabled = preferredAudio.playback
        micEnabled = preferredAudio.microphone
        guard audioEnabled || micEnabled else { return }

        let constraints = RTCMediaConstraints(mandatoryConstraints: nil,
                optionalConstraints: ["OfferToReceiveAudio": "true", "OfferToReceiveVideo": "false"])
        guard let audio = factory.peerConnection(with: video.configuration, constraints: constraints, delegate: self)
        else { throw WebRTCError.factoryNotInitialized }
        audioPeerConnection = audio
        if micEnabled { setupLocalMicrophoneTrackIfNeeded(factory: factory, peerConnection: audio) }

        let response = try await requestJanus(["janus": "attach", "plugin": "janus.plugin.ustreamer",
            "transaction": makeJanusTransaction(), "session_id": session])
        guard peerConnection === video, audioPeerConnection === audio else { throw CancellationError() }
        guard let data = response["data"] as? [String: Any], let handle = data["id"] as? Int else {
            throw WebRTCError.signalingConnectionLost
        }
        janusAudioHandleId = handle
        guard !isStreamPausedForBackground else { throw CancellationError() }
#if os(iOS)
        enableNativeAudio()
#endif
        try await sendJanusMessage([
            "janus": "message", "transaction": makeJanusTransaction(), "session_id": session, "handle_id": handle,
            "body": ["request": "watch", "params": ["orientation": 0, "audio": audioEnabled, "video": false,
                                                      "mic": micEnabled, "camera": false]]
        ])
    }

    private func startJanusKeepAlive() {
        janusKeepAliveTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 25.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                do {
                    try await self.sendJanusKeepAlive()
                } catch {
                    // Ignore keepalive errors, next user action will reconnect
                }
            }
        }
        timer.tolerance = 5.0
        janusKeepAliveTimer = timer
    }

    private func sendJanusKeepAlive() async throws {
        guard let sessionId = janusSessionId else { return }
        try await sendJanusMessage([
            "janus": "keepalive",
            "session_id": sessionId,
            "transaction": makeJanusTransaction(),
        ])
    }

    private func janusHandleID(forPeerConnectionID pcID: ObjectIdentifier) -> Int? {
        if let audioPC = audioPeerConnection, pcID == ObjectIdentifier(audioPC) {
            return janusAudioHandleId
        }
        if let videoPC = peerConnection, pcID == ObjectIdentifier(videoPC) {
            return janusHandleId
        }
        return nil
    }

    private func sendJanusTrickleCandidate(sdp: String, sdpMid: String?, sdpMLineIndex: Int32, handleId: Int) async throws {
        guard let sessionId = janusSessionId else {
            return
        }

        try await sendJanusMessage([
            "janus": "trickle",
            "candidate": [
                "candidate": sdp,
                "sdpMid": sdpMid ?? "0",
                "sdpMLineIndex": Int(sdpMLineIndex),
            ],
            "transaction": makeJanusTransaction(),
            "session_id": sessionId,
            "handle_id": handleId,
        ])
    }

    private func sendJanusTrickleCompleted(handleId: Int) async throws {
        guard let sessionId = janusSessionId else {
            return
        }

        try await sendJanusMessage([
            "janus": "trickle",
            "candidate": ["completed": true],
            "transaction": makeJanusTransaction(),
            "session_id": sessionId,
            "handle_id": handleId,
        ])
    }

    private func makeJanusTransaction() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    // Register the reply before sending. A fast local KVM can answer during the send.
    private func requestJanus(_ message: [String: Any]) async throws -> [String: Any] {
        guard let socket = webSocketTask, let id = message["transaction"] as? String,
              let data = try? JSONSerialization.data(withJSONObject: message),
              let text = String(data: data, encoding: .utf8) else { throw WebRTCError.signalingConnectionLost }
        let timeout = Task { @MainActor in
            try await Task.sleep(for: .seconds(10))
            janusWaiters.removeValue(forKey: id)?.resume(throwing: URLError(.timedOut))
        }
        defer { timeout.cancel() }
        let payload: SendableBox<[String: Any]> = try await withCheckedThrowingContinuation { continuation in
            janusWaiters[id] = continuation
            Task {
                do { try await socket.send(.string(text)) }
                catch { janusWaiters.removeValue(forKey: id)?.resume(throwing: error) }
            }
        }
        return payload.value
    }

    private func sendJanusMessage(_ message: [String: Any]) async throws {
        guard let webSocketTask = webSocketTask,
              let data = try? JSONSerialization.data(withJSONObject: message),
              let text = String(data: data, encoding: .utf8) else {
            throw WebRTCError.signalingConnectionLost
        }
        try await webSocketTask.send(.string(text))
    }

    private func normalizedWebSocketURL(_ url: URL) -> URL {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }

        if comps.scheme == "https" {
            comps.scheme = "wss"
        } else if comps.scheme == "http" {
            comps.scheme = "ws"
        } else if comps.scheme == nil {
            comps.scheme = "wss"
        }

        return comps.url ?? url
    }
    
    private func listenForSignalingMessages(on socket: URLSessionWebSocketTask) async {
        while socket === webSocketTask {
            do {
                let message = try await socket.receive()
                guard socket === webSocketTask else { return }
                await handleSignalingMessage(message)
            } catch {
                guard socket === webSocketTask else { return }
                signalingLost = true
                let pending = janusWaiters
                janusWaiters.removeAll()
                for waiter in pending.values { waiter.resume(throwing: error) }
                print("WebSocket receive error: \(error)")
                isConnecting = false
                if isConnected || hasEverConnectedToStream || lastDisconnectReason == nil {
                    lastDisconnectReason = "Signaling connection lost"
                }
                break
            }
        }
    }
    
    private func handleSignalingMessage(_ message: URLSessionWebSocketTask.Message) async {
        switch message {
        case .string(let string):
            guard let data = string.data(using: .utf8),
                  let signalingMessage = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return
            }

            await handleJanusMessage(signalingMessage)
            
        case .data(let data):
            guard let signalingMessage = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return
            }

            await handleJanusMessage(signalingMessage)
            
        @unknown default:
            break
        }
    }

    private func handleJanusMessage(_ message: [String: Any]) async {
        if let transaction = message["transaction"] as? String,
           let waiter = janusWaiters.removeValue(forKey: transaction) {
            waiter.resume(returning: SendableBox(value: message))
            return
        }

        guard let janusType = message["janus"] as? String else { return }
        if let sender = message["sender"] as? Int, sender != janusHandleId && sender != janusAudioHandleId { return }
        if let sender = message["sender"] as? Int, sender == janusAudioHandleId {
            let plugin = (message["plugindata"] as? [String: Any])?["data"] as? [String: Any]
            if janusType == "error" || plugin?["error"] != nil {
                audioFailed(WebRTCError.signalingConnectionLost)
                return
            }
        }
        if janusType == "trickle" {
            guard let candidateObj = message["candidate"] as? [String: Any],
                  let candidateString = candidateObj["candidate"] as? String,
                  let videoPeerConnection = peerConnection else {
                return
            }

            let senderHandleId = message["sender"] as? Int
            let peerConnection: RTCPeerConnection
            if let senderHandleId, senderHandleId == janusAudioHandleId, let audioPeerConnection {
                peerConnection = audioPeerConnection
            } else {
                peerConnection = videoPeerConnection
            }

            if (candidateObj["completed"] as? Bool) == true {
                return
            }

            let sdpMid = candidateObj["sdpMid"] as? String
            let sdpMLineIndex: Int32
            if let idx32 = candidateObj["sdpMLineIndex"] as? Int32 {
                sdpMLineIndex = idx32
            } else if let idx = candidateObj["sdpMLineIndex"] as? Int {
                sdpMLineIndex = Int32(idx)
            } else {
                sdpMLineIndex = 0
            }
            let iceCandidate = RTCIceCandidate(sdp: candidateString, sdpMLineIndex: sdpMLineIndex, sdpMid: sdpMid)
            try? await peerConnection.add(iceCandidate)
            return
        }

        if janusType != "event" { return }

        let senderHandleId = message["sender"] as? Int
        guard let jsep = message["jsep"] as? [String: Any],
              let jsepType = jsep["type"] as? String,
              jsepType == "offer",
              let sdpString = jsep["sdp"] as? String else {
            return
        }

        await handleOfferSDP(sdpString, senderHandleId: senderHandleId)
    }
    
    private func handleOfferSDP(_ sdpString: String, senderHandleId: Int?) async {
        guard let videoHandleId = janusHandleId else { return }

        let peerConnection: RTCPeerConnection?
        let handleId: Int?
        if let senderHandleId, senderHandleId == janusAudioHandleId {
            peerConnection = audioPeerConnection
            handleId = janusAudioHandleId
        } else {
            peerConnection = self.peerConnection
            handleId = videoHandleId
        }

        guard let peerConnection, let handleId else { return }
        
        let sessionDescription = RTCSessionDescription(
            type: .offer,
            sdp: sdpString
        )
        
        do {
            try await peerConnection.setRemoteDescription(sessionDescription)
        } catch {
            print("Failed to set remote description: \(error)")
        }
        
        // Create and send answer
        await createAndSendAnswer(peerConnection: peerConnection, handleId: handleId)
    }

    private func createAndSendAnswer(peerConnection: RTCPeerConnection, handleId: Int) async {

        do {
            let sessionDescription = try await peerConnection.answer(
                for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
            )
            try await peerConnection.setLocalDescription(sessionDescription)
        } catch {
            print("Failed to create/send answer: \(error)")
            return
        }
        
        // Send answer to Janus
        guard peerConnection === self.peerConnection || peerConnection === self.audioPeerConnection,
              let localDescription = peerConnection.localDescription,
              let sessionId = janusSessionId else {
            return
        }

        let startTransaction = makeJanusTransaction()
        do {
            try await sendJanusMessage([
                "janus": "message",
                "body": ["request": "start"],
                "transaction": startTransaction,
                "session_id": sessionId,
                "handle_id": handleId,
                "jsep": [
                    "type": "answer",
                    "sdp": localDescription.sdp,
                ],
            ])
        } catch {
            print("Failed to send Janus answer: \(error)")
        }
    }
    
    private func startLatencyMonitoring() {
        stopLatencyMonitoring()
        let interval = statsPollInterval
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                await self.measureStreamStats()
            }
        }
        timer.tolerance = interval * 0.25
        connectionTimer = timer
        Task { @MainActor [weak self] in
            await self?.measureStreamStats()
        }
    }

    private func stopLatencyMonitoring() {
        connectionTimer?.invalidate()
        connectionTimer = nil
    }

    private func startStreamHealthMonitoring() {
        stopStreamHealthMonitoring()
        let timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                guard self.isConnected, !self.isVideoRenderingPaused, !self.isStreamPausedForBackground else { return }
                let now = CACurrentMediaTime()
                let lastFrame = self.getLastVideoFrameTime()
                let age = lastFrame.map { now - $0 }
                let ageSeconds = age.map { max(0, Int($0.rounded())) }

                if let age, age > self.streamStallThresholdSeconds {
                    self.setIfChanged(\.lastVideoFrameAgeSeconds, to: ageSeconds)
                    if !self.isStreamStalled {
                        self.isStreamStalled = true
                        self.lastDisconnectReason = "Video stream stalled"
                    }
                    return
                }

                if lastFrame == nil,
                   let connectedAt = self.connectedIceTime,
                   now - connectedAt > self.initialFrameTimeoutSeconds {
                    self.setIfChanged(\.lastVideoFrameAgeSeconds, to: nil)
                    if !self.isStreamStalled {
                        self.isStreamStalled = true
                        self.lastDisconnectReason = "Video stream stalled"
                    }
                    return
                }

                self.setIfChanged(\.lastVideoFrameAgeSeconds, to: self.statsPollingEnabled ? ageSeconds : nil)
                if self.isStreamStalled {
                    self.isStreamStalled = false
                    self.lastDisconnectReason = nil
                }
            }
        }
        timer.tolerance = 0.5
        streamHealthTimer = timer
    }

    private func stopStreamHealthMonitoring() {
        streamHealthTimer?.invalidate()
        streamHealthTimer = nil
    }

    private func setIfChanged<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<WebRTCManager, T>, to value: T) {
        if self[keyPath: keyPath] != value {
            self[keyPath: keyPath] = value
        }
    }

    private func parseInboundRTPStats(
        from report: RTCStatisticsReport,
        mediaKind: String,
        now: TimeInterval,
        tracker: inout InboundRTPTracker
    ) -> InboundRTPStats? {
        var bytesReceived: Int64?
        var jitterSeconds: Double?
        var jitterBufferDelaySeconds: Double?
        var jitterBufferEmittedCount: Double?
        var totalDecodeTimeSeconds: Double?
        var framesDecoded: Double?
        var packetsLost: Int?
        var currentRoundTripTimeSeconds: Double?
        var codecId: String?
        var decoderImplementation: String?

        for statistic in report.statistics.values {
            if statistic.type == "candidate-pair" {
                let selected = (statistic.values["selected"] as? Bool)
                    ?? ((statistic.values["selected"] as? NSNumber)?.boolValue)
                    ?? false
                guard selected else { continue }
                if let rtt = (statistic.values["currentRoundTripTime"] as? NSNumber)?.doubleValue {
                    currentRoundTripTimeSeconds = rtt
                }
                continue
            }

            guard statistic.type == "inbound-rtp" else { continue }
            if let kind = statistic.values["kind"] as? String, kind != mediaKind { continue }
            if let mediaType = statistic.values["mediaType"] as? String, mediaType != mediaKind { continue }

            bytesReceived = (statistic.values["bytesReceived"] as? NSNumber)?.int64Value
            jitterSeconds = (statistic.values["jitter"] as? NSNumber)?.doubleValue
            jitterBufferDelaySeconds = (statistic.values["jitterBufferDelay"] as? NSNumber)?.doubleValue
            jitterBufferEmittedCount = (statistic.values["jitterBufferEmittedCount"] as? NSNumber)?.doubleValue
            totalDecodeTimeSeconds = (statistic.values["totalDecodeTime"] as? NSNumber)?.doubleValue
            framesDecoded = (statistic.values["framesDecoded"] as? NSNumber)?.doubleValue
            packetsLost = (statistic.values["packetsLost"] as? NSNumber)?.intValue
            codecId = statistic.values["codecId"] as? String
            decoderImplementation = statistic.values["decoderImplementation"] as? String
            break
        }

        guard let bytesReceived else {
            tracker.reset()
            return nil
        }

        var kbps: Int?
        if let lastBytes = tracker.lastBytesReceived, let lastTs = tracker.lastBytesTimestamp {
            let dt = now - lastTs
            let db = Double(bytesReceived - lastBytes)
            if dt > 0, db >= 0 {
                kbps = Int((db * 8.0 / dt) / 1000.0)
            }
        }

        let playoutDelayMs: Int? = {
            guard let jitterBufferDelaySeconds,
                  let jitterBufferEmittedCount,
                  jitterBufferEmittedCount > 0 else {
                return nil
            }
            if let lastDelay = tracker.lastJitterBufferDelaySeconds,
               let lastEmitted = tracker.lastJitterBufferEmittedCount {
                let dDelay = jitterBufferDelaySeconds - lastDelay
                let dEmit = jitterBufferEmittedCount - lastEmitted
                if dDelay >= 0, dEmit > 0 {
                    return Int(((dDelay / dEmit) * 1000.0).rounded())
                }
            }
            return Int(((jitterBufferDelaySeconds / jitterBufferEmittedCount) * 1000.0).rounded())
        }()

        let decodeMs: Int? = {
            guard let totalDecodeTimeSeconds, let framesDecoded, framesDecoded > 0 else { return nil }
            return Int(((totalDecodeTimeSeconds / framesDecoded) * 1000.0).rounded())
        }()

        let codec: String? = codecId.flatMap { id in
            guard let mimeType = report.statistics[id]?.values["mimeType"] as? String else { return nil }
            if mimeType.hasPrefix("video/") { return String(mimeType.dropFirst("video/".count)) }
            if mimeType.hasPrefix("audio/") { return String(mimeType.dropFirst("audio/".count)) }
            return mimeType
        }
        let decoder = decoderImplementation.flatMap { $0.isEmpty ? nil : $0 }

        tracker.lastBytesReceived = bytesReceived
        tracker.lastBytesTimestamp = now
        tracker.lastJitterBufferDelaySeconds = jitterBufferDelaySeconds
        tracker.lastJitterBufferEmittedCount = jitterBufferEmittedCount

        return InboundRTPStats(
            kbps: kbps,
            playoutDelayMs: playoutDelayMs,
            jitterMs: jitterSeconds.map { Int(($0 * 1000.0).rounded()) },
            decodeMs: decodeMs,
            packetsLost: packetsLost,
            roundTripTimeMs: currentRoundTripTimeSeconds.map { Int(($0 * 1000.0).rounded()) },
            codec: codec,
            decoderImplementation: decoder
        )
    }

    private func applyVideoStats(_ stats: InboundRTPStats?) {
        if stats == nil { videoRTPTracker.reset() }
        setIfChanged(\.inboundVideoKbps, to: stats?.kbps)
        setIfChanged(\.inboundVideoPlayoutDelayMs, to: stats?.playoutDelayMs)
        setIfChanged(\.inboundVideoJitterMs, to: stats?.jitterMs)
        setIfChanged(\.inboundVideoDecodeMs, to: stats?.decodeMs)
        setIfChanged(\.inboundVideoCodec, to: stats?.codec)
        setIfChanged(\.inboundVideoDecoder, to: stats?.decoderImplementation)
        setIfChanged(\.inboundVideoPacketsLost, to: stats?.packetsLost)
        setIfChanged(\.iceCurrentRoundTripTimeMs, to: stats?.roundTripTimeMs)
        setIfChanged(\.latency, to: stats?.roundTripTimeMs ?? 0)
    }

    private func applyAudioStats(_ stats: InboundRTPStats?) {
        if stats == nil { audioRTPTracker.reset() }
        setIfChanged(\.inboundAudioKbps, to: stats?.kbps)
        setIfChanged(\.inboundAudioPlayoutDelayMs, to: stats?.playoutDelayMs)
        setIfChanged(\.inboundAudioJitterMs, to: stats?.jitterMs)
        setIfChanged(\.inboundAudioPacketsLost, to: stats?.packetsLost)
        setIfChanged(\.audioIceCurrentRoundTripTimeMs, to: stats?.roundTripTimeMs)
    }

    private func measureStreamStats() async {
        guard statsPollingEnabled, !isStreamPausedForBackground, let peerConnection else {
            applyVideoStats(nil)
            applyAudioStats(nil)
            return
        }

        let videoReport = await peerConnection.statistics()
        guard !isStreamPausedForBackground, self.peerConnection === peerConnection else { return }
        let videoStats = parseInboundRTPStats(from: videoReport, mediaKind: "video", now: CACurrentMediaTime(), tracker: &videoRTPTracker)
        applyVideoStats(videoStats)
        guard videoStats != nil else { return }

        guard let audioPeerConnection else {
            applyAudioStats(nil)
            return
        }

        let audioReport = await audioPeerConnection.statistics()
        guard !isStreamPausedForBackground, self.audioPeerConnection === audioPeerConnection else { return }
        let audioStats = parseInboundRTPStats(from: audioReport, mediaKind: "audio", now: CACurrentMediaTime(), tracker: &audioRTPTracker)
        applyAudioStats(audioStats)
    }

    func sendInputEvent(_ event: InputEvent) {
    }
    
#if os(macOS)
    func pauseStreamForBackground() async {
        guard !isStreamPausedForBackground,
              isConnected || peerConnection != nil || janusSessionId != nil else {
            return
        }
        isStreamPausedForBackground = true
        let generation = streamGeneration
        if let sessionId = janusSessionId {
            for handleId in [janusHandleId, janusAudioHandleId].compactMap({ $0 }) {
                guard streamGeneration == generation, isStreamPausedForBackground else { return }
                try? await sendJanusMessage([
                    "janus": "detach",
                    "transaction": makeJanusTransaction(),
                    "session_id": sessionId,
                    "handle_id": handleId,
                ])
            }
        }
        guard streamGeneration == generation, isStreamPausedForBackground else { return }
        teardownTransport(endingSession: false, preserveBackgroundPause: true)
    }

    func resumeStreamFromBackground(turnCredentials: GLKVMTurnCredentials? = nil) async {
        guard isStreamPausedForBackground, let device = lastConnectedDevice else { return }
        isStreamPausedForBackground = false
        await reconnect(to: device, turnCredentials: turnCredentials)
    }
#endif

    func disconnect(endingSession: Bool = false) {
        teardownTransport(endingSession: endingSession, preserveBackgroundPause: false)
    }

    private func teardownTransport(endingSession: Bool, preserveBackgroundPause: Bool) {
        audioEnabled = false
        micEnabled = false
        audioNotice = nil
#if os(macOS)
        if endingSession || preserveBackgroundPause {
            audioDeviceChangeDebounceTask?.cancel()
            audioDeviceChangeDebounceTask = nil
            stopAudioDeviceChangeMonitoring()
        }
#endif
        if endingSession {
            statsPollingEnabled = false
            streamHealthState.withLock { $0.statsPollingEnabled = false }
            lastConnectedDevice = nil
            audioSettings = ConnectionAudioSettings(defaults: audioDefaults)
        }
        if !preserveBackgroundPause {
            isStreamPausedForBackground = false
            signalingLost = false
        }
        streamGeneration = UUID()
        updatingAudio = false
        stopLatencyMonitoring()
        stopStreamHealthMonitoring()

        janusKeepAliveTimer?.invalidate()
        janusKeepAliveTimer = nil
        janusSessionId = nil
        janusHandleId = nil
        janusAudioHandleId = nil
        let waiters = janusWaiters
        janusWaiters.removeAll()
        for (_, waiter) in waiters {
            waiter.resume(throwing: WebRTCError.signalingConnectionLost)
        }
        
        webSocketTask?.cancel()
        webSocketTask = nil
        signalingSession?.invalidateAndCancel()
        signalingSession = nil

#if os(iOS)
        detachIOSVideoRenderers()
#elseif os(macOS)
        if let videoTrack {
            videoTrack.remove(self)
            if isVideoViewAttached, let videoView {
                videoTrack.remove(videoView)
            }
        }
#endif
        videoTrack = nil
        isVideoViewAttached = false
        
        peerConnection?.close()
        peerConnection = nil

        clearAudioPeer()
        
        videoView = nil
        setIfChanged(\.isConnected, to: false)
        setIfChanged(\.isConnecting, to: false)
        setIfChanged(\.hasEverConnectedToStream, to: false)
        setIfChanged(\.isStreamStalled, to: false)
        if !preserveBackgroundPause {
            setIfChanged(\.lastDisconnectReason, to: nil)
            setIfChanged(\.connectFailureMessage, to: nil)
        }
        setIfChanged(\.lastVideoFrameAgeSeconds, to: nil)
        connectedIceTime = nil
        setIfChanged(\.videoSize, to: nil)
        setFrameCaptureEnabled(false)
        setIfChanged(\.inboundFps, to: nil)
        applyVideoStats(nil)
        applyAudioStats(nil)
        streamHealthState.withLock { state in
            state.reset()
#if os(iOS)
            state.isVideoRenderingPaused = isVideoRenderingPaused
#endif
        }
    }

    private static func ensureMicrophoneAccess() async -> Bool {
#if os(iOS)
        return await AVAudioApplication.requestRecordPermission()
#elseif canImport(AVFoundation)
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    continuation.resume(returning: granted)
                }
            }
        default:
            return false
        }
#else
        return false
#endif
    }

    private func setupLocalMicrophoneTrackIfNeeded(factory: RTCPeerConnectionFactory, peerConnection: RTCPeerConnection?) {
        guard localAudioTrack == nil else { return }
        guard let peerConnection else { return }

        let audioSource = factory.audioSource(with: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil))
        let audioTrack = factory.audioTrack(with: audioSource, trackId: "audio0")
        localAudioTrack = audioTrack
        localAudioSender = peerConnection.add(audioTrack, streamIds: ["stream0"])
    }
}

// MARK: - RTCPeerConnectionDelegate
extension WebRTCManager: RTCPeerConnectionDelegate {
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}

    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCIceConnectionState) {
        let pcID = ObjectIdentifier(peerConnection)
        Task { @MainActor in
            // Drive UI connection state from the video peer connection only.
            // Audio may connect/disconnect independently when split into a separate PeerConnection.
            guard let videoPC = self.peerConnection, pcID == ObjectIdentifier(videoPC) else {
                return
            }

            let connected = (stateChanged == .connected || stateChanged == .completed)
            self.setIfChanged(\.isConnected, to: connected)
            if connected {
                self.setIfChanged(\.isConnecting, to: false)
                self.setIfChanged(\.hasEverConnectedToStream, to: true)
                self.connectedIceTime = CACurrentMediaTime()
                self.setIfChanged(\.lastDisconnectReason, to: nil)
                if !self.isVideoRenderingPaused {
                    self.startStreamHealthMonitoring()
                }
            } else if stateChanged == .disconnected || stateChanged == .failed || stateChanged == .closed {
                self.stopStreamHealthMonitoring()
                self.setIfChanged(\.isStreamStalled, to: false)
                self.setIfChanged(\.lastVideoFrameAgeSeconds, to: nil)
                self.setIfChanged(\.isConnecting, to: false)
                switch stateChanged {
                case .disconnected: self.setIfChanged(\.lastDisconnectReason, to: "Video connection lost")
                case .failed: self.setIfChanged(\.lastDisconnectReason, to: "Video connection failed")
                case .closed: self.setIfChanged(\.lastDisconnectReason, to: "Video connection closed")
                default: break
                }
            }
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCIceGatheringState) {
        let pcID = ObjectIdentifier(peerConnection)
        Task { @MainActor in
            guard stateChanged == .complete, let handleId = self.janusHandleID(forPeerConnectionID: pcID) else { return }
            try? await self.sendJanusTrickleCompleted(handleId: handleId)
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let pcID = ObjectIdentifier(peerConnection)
        let sdp = candidate.sdp
        let sdpMid = candidate.sdpMid
        let sdpMLineIndex = candidate.sdpMLineIndex
        Task { @MainActor in
            guard let handleId = self.janusHandleID(forPeerConnectionID: pcID) else { return }
            do {
                try await self.sendJanusTrickleCandidate(sdp: sdp, sdpMid: sdpMid, sdpMLineIndex: sdpMLineIndex, handleId: handleId)
            } catch {
                print("Failed to send Janus ICE candidate: \(error)")
            }
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams: [RTCMediaStream]) {
        let pcID = ObjectIdentifier(peerConnection)
        let trackBox = SendableBox(value: rtpReceiver.track)
        Task { @MainActor in
            if let audioPC = self.audioPeerConnection,
               pcID == ObjectIdentifier(audioPC),
               let track = trackBox.value as? RTCAudioTrack {
                track.isEnabled = self.audioEnabled
                track.source.volume = self.playbackVolume
                return
            }
            guard let videoPC = self.peerConnection, pcID == ObjectIdentifier(videoPC) else { return }
            guard let track = trackBox.value as? RTCVideoTrack else { return }
#if os(iOS)
            self.detachIOSVideoRenderers()
#endif
            self.videoTrack = track
            self.isVideoViewAttached = false
            self.updateVideoViewAttachment()
#if os(macOS)
            track.add(self)
#endif
        }
    }
}

// MARK: - RTCVideoRenderer
extension WebRTCManager: RTCVideoRenderer {
    nonisolated func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }

        let now = CACurrentMediaTime()
        let minInterval: CFTimeInterval = 0.5

        let fpsToPublish: Double? = streamHealthState.withLock { state in
#if os(iOS)
            guard !state.isVideoRenderingPaused else { return nil }
#endif
            state.lastVideoFrameTime = now

            if state.isFrameCaptureEnabled,
               now - state.lastFrameCaptureTime >= minInterval,
               let cvBuffer = frame.buffer as? RTCCVPixelBuffer {
                state.lastFrameCaptureTime = now
                state.currentFrameBox = SendableBox(value: cvBuffer.pixelBuffer)
                state.ocrFrameSequence &+= 1
            }

            guard state.statsPollingEnabled, !state.isVideoRenderingPaused else {
                return nil
            }

            if state.fpsWindowStartTime == 0 {
                state.fpsWindowStartTime = now
                state.lastFpsPublishTime = now
            }

            state.fpsFrameCount += 1

            guard now - state.lastFpsPublishTime >= 0.5 else { return nil }
            let dt = now - state.fpsWindowStartTime
            // Both the title and the statistics panel display whole frames per second.
            let fps = dt > 0 ? (Double(state.fpsFrameCount) / dt).rounded() : nil
            state.fpsWindowStartTime = now
            state.fpsFrameCount = 0
            state.lastFpsPublishTime = now

            guard let fps, fps != state.lastPublishedFps else { return nil }
            state.lastPublishedFps = fps
            return fps
        }

        if let fpsToPublish {
            Task { @MainActor in
                guard self.statsPollingEnabled, !self.isVideoRenderingPaused, !self.isStreamPausedForBackground else { return }
                self.setIfChanged(\.inboundFps, to: fpsToPublish)
            }
        }
    }

    nonisolated func setSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        Task { @MainActor in
#if os(iOS)
            guard self.isVideoViewAttached else { return }
#endif
            self.setIfChanged(\.videoSize, to: size)
        }
    }
}

// MARK: - Supporting Types
enum WebRTCError: Error {
    case factoryNotInitialized
    case invalidSignalingURL
    case signalingConnectionLost
    case signalingRejected(statusCode: Int)
    case peerConnectionFailed

    /// Text for the main window and the menu bar alert when the video connection could not be set up.
    static func connectFailureMessage(for error: Error) -> String {
        guard case WebRTCError.signalingRejected(let statusCode) = error else {
            return String(describing: error)
        }
        if statusCode == 502 {
            // GLKVM stops Janus when Video → Transfer is "WebRTC (Native)", so /janus/ws answers 502.
            return "The device's WebRTC video service is not running (HTTP 502 from /janus/ws). This happens when Video → Transfer is set to \"WebRTC (Native)\". Switch Video → Transfer to \"WebRTC\" in the device's web UI, then reconnect."
        }
        return "The device refused the video signaling connection (HTTP \(statusCode) from /janus/ws)."
    }
}

struct InputMessage: Codable, Sendable {
    let type: String
    let timestamp: TimeInterval?
}

#else

@Observable
@MainActor
final class WebRTCManager: NSObject {
    var isConnected = false
    var isConnecting = false
    var hasEverConnectedToStream = false
    var isStreamStalled = false
    private(set) var isStreamPausedForBackground = false
    var lastDisconnectReason: String?
    var lastVideoFrameAgeSeconds: Int?
    var latency: Int = 0
    var inboundVideoCodec: String?
    var inboundVideoDecoder: String?
    var currentFrame: CVPixelBuffer?
    var ocrFrameSequence: UInt64 { 0 }
    var audioEnabled = false
    var micEnabled = false

    func setStatsPollingEnabled(_ enabled: Bool) {}

    func setStatsPollInterval(_ interval: TimeInterval) {}

    func setVideoRenderingPaused(_ paused: Bool) {}

    func pauseStreamForBackground() async {
        guard !isStreamPausedForBackground else { return }
        isStreamPausedForBackground = true
        isConnected = false
        isConnecting = false
        inboundVideoCodec = nil
        inboundVideoDecoder = nil
    }

    func resumeStreamFromBackground(turnCredentials: GLKVMTurnCredentials? = nil) async {
        guard isStreamPausedForBackground else { return }
        isStreamPausedForBackground = false
    }
    
    func connect(to device: KVMDevice, turnCredentials: GLKVMTurnCredentials? = nil) async throws {
        isStreamPausedForBackground = false
        isConnected = false
    }

    func reconnect(to device: KVMDevice, turnCredentials: GLKVMTurnCredentials? = nil) async {
        disconnect()
    }
    
    func sendInputEvent(_ event: InputEvent) {
    }
    
    func disconnect() {
        isConnected = false
        isConnecting = false
        hasEverConnectedToStream = false
        isStreamStalled = false
        isStreamPausedForBackground = false
        lastDisconnectReason = nil
        lastVideoFrameAgeSeconds = nil
        latency = 0
        inboundVideoCodec = nil
        inboundVideoDecoder = nil
        currentFrame = nil
    }
}

#endif
