import Foundation
#if canImport(CoreVideo)
import CoreVideo
#endif
#if os(macOS)
import AppKit
import CoreAudio
#elseif os(iOS) || os(visionOS)
import UIKit
#endif
import QuartzCore
#if canImport(WebRTC)
@preconcurrency import WebRTC
#elseif canImport(LiveKitWebRTC)
@preconcurrency import LiveKitWebRTC
#endif
#if canImport(AVFoundation)
import AVFoundation
#endif
import Network
#if os(visionOS)
import os
#endif
import Observation
import Synchronization
import OverlookFoundation
import OverlookDevice
#if os(macOS)
import OverlookWebRTCBridge
#endif

#if os(visionOS)
/// Bridges `LKRTCDefaultAudioProcessingModule`'s weak `capturePostProcessingDelegate` to a
/// dynamically swappable `AudioCaptureProcessor` without blocking the audio thread.
final class VisionOSCapturePostProcessor: NSObject, RTCAudioCustomProcessingDelegate, @unchecked Sendable {
    private var lock = os_unfair_lock()
    private var processor: (any AudioCaptureProcessor)?
    private var builder: ((Int, Int) -> (any AudioCaptureProcessor)?)?
    private var lastSampleRate: Int = Int(AUSoundIsolationProcessor.supportedSampleRate)
    private var lastChannels: Int = 1

    private var isSupportedFormatLocked: Bool {
        lastChannels == 1 && abs(Double(lastSampleRate) - AUSoundIsolationProcessor.supportedSampleRate) <= 1.0
    }

    var activeLatencyMs: Double? {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard isSupportedFormatLocked, let processor, !processor.isBypassed else { return nil }
        return processor.reportedLatencyMs
    }

    var latestSpeechActivity: SpeechActivitySnapshot? {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        guard isSupportedFormatLocked else { return nil }
        return processor?.latestSpeechActivity
    }

    var currentSampleRate: Double {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return Double(lastSampleRate)
    }

    func configure(builder: ((Int, Int) -> (any AudioCaptureProcessor)?)?) {
        let previous: (any AudioCaptureProcessor)?
        let sampleRate: Int
        let channels: Int
        let supported: Bool
        os_unfair_lock_lock(&lock)
        self.builder = builder
        sampleRate = lastSampleRate
        channels = lastChannels
        supported = isSupportedFormatLocked
        previous = processor
        processor = nil
        os_unfair_lock_unlock(&lock)

        previous?.releaseResources()

        guard supported, let builder, let rebuilt = builder(sampleRate, channels) else { return }
        os_unfair_lock_lock(&lock)
        if lastSampleRate == sampleRate, lastChannels == channels, !rebuilt.isBypassed {
            processor = rebuilt
        } else {
            rebuilt.releaseResources()
        }
        os_unfair_lock_unlock(&lock)
    }

    func audioProcessingInitialize(sampleRate sampleRateHz: Int, channels: Int) {
        os_unfair_lock_lock(&lock)
        let formatChanged = (lastSampleRate != sampleRateHz) || (lastChannels != channels)
        lastSampleRate = sampleRateHz
        lastChannels = channels
        if !isSupportedFormatLocked {
            processor?.releaseResources()
            processor = nil
        } else if processor == nil || processor?.isBypassed == true || formatChanged {
            processor?.releaseResources()
            processor = builder?(sampleRateHz, channels)
        } else {
            processor?.reset()
        }
        os_unfair_lock_unlock(&lock)
    }

    func audioProcessingProcess(audioBuffer: RTCAudioBuffer) {
        guard os_unfair_lock_trylock(&lock) else { return }
        let active = processor
        if isSupportedFormatLocked,
           let active,
           !active.isBypassed,
           audioBuffer.channels == 1,
           audioBuffer.frames > 0 {
            _ = active.process(inPlace: audioBuffer.rawBuffer(forChannel: 0), count: Int(audioBuffer.frames))
        }
        os_unfair_lock_unlock(&lock)
    }

    func audioProcessingRelease() {
        os_unfair_lock_lock(&lock)
        processor?.releaseResources()
        processor = nil
        os_unfair_lock_unlock(&lock)
    }
}
#endif

#if canImport(WebRTC) || canImport(LiveKitWebRTC)
@Observable
@MainActor
public final class WebRTCManager: NSObject, InputTransport {
#if os(macOS)
    public typealias VideoRendererView = NSView & RTCVideoRenderer
#else
    public typealias VideoRendererView = UIView & RTCVideoRenderer
#endif
    public var videoView: VideoRendererView?
    public var isConnected = false
    public var latency: Int = 0
    // OCR reads these on demand without triggering SwiftUI body invalidation.
    public var currentFrame: CVPixelBuffer? {
        streamHealthState.withLock { $0.currentFrameBox?.value }
    }
    public var ocrFrameSequence: UInt64 {
        streamHealthState.withLock { $0.ocrFrameSequence }
    }
    public var videoSize: CGSize?
    public var inboundVideoKbps: Int?
    public var inboundFps: Double?
    public var inboundVideoPlayoutDelayMs: Int?
    public var inboundVideoJitterMs: Int?
    public var inboundVideoDecodeMs: Int?
    public var inboundVideoCodec: String?
    public var inboundVideoDecoder: String?
    public var inboundVideoPacketsLost: Int?
    public var iceCurrentRoundTripTimeMs: Int?
    public var inboundAudioKbps: Int?
    public var inboundAudioPlayoutDelayMs: Int?
    public var inboundAudioJitterMs: Int?
    public var inboundAudioPacketsLost: Int?
    public var audioIceCurrentRoundTripTimeMs: Int?
    public var audioTelemetry = AudioPipelineTelemetry()
    public internal(set) var featureFlags: AudioFeatureFlags
    public var useCustomAudioDeviceForSystemDefault = true
    public var preferNonBluetoothMicWhenBluetoothOutputActive = true
    public internal(set) var audioEnabled = false
    public internal(set) var micEnabled = false
    public internal(set) var updatingAudio = false
    public internal(set) var audioNotice: String?
    var audioSettings: ConnectionAudioSettings
    var preferredAudio: ConnectionAudioPreferences { audioPreferences(for: lastConnectedDevice) }
    public var playbackVolume: Double {
        get { audioPreferences(for: lastConnectedDevice).volume }
        set { setPlaybackVolume(newValue, for: lastConnectedDevice) }
    }
    @ObservationIgnored let audioDefaults: UserDefaults
    @ObservationIgnored var streamGeneration = UUID()
    public var isConnecting = false
    public var hasEverConnectedToStream = false
    public var hasReceivedVideoFrame = false
    public var isStreamStalled = false
    public internal(set) var isStreamPausedForBackground = false
    public internal(set) var signalingLost = false
    public var lastDisconnectReason: String?
    public var lastVideoFrameAgeSeconds: Int?
    /// Set when the last connect attempt failed before any video arrived; shown in place of the video.
    public var connectFailureMessage: String?

    @ObservationIgnored var peerConnection: RTCPeerConnection?
    @ObservationIgnored var audioPeerConnection: RTCPeerConnection?
    @ObservationIgnored var audioNeedsReconcile = false
    @ObservationIgnored var audioRecoveryTask: Task<Void, Never>?
    @ObservationIgnored var audioRecoveryAttempt: Int = 0
    @ObservationIgnored var audioSetupStartTimeNs: UInt64?
#if os(iOS) || os(visionOS)
    @ObservationIgnored var ownsNativeAudioSession = false
    @ObservationIgnored var hasRegisteredNativeAudioDelegates = false
    @ObservationIgnored var persistedPreferredInputUID: String?
    @ObservationIgnored var isHandlingMediaServicesReset = false
#endif
#if os(visionOS)
    @ObservationIgnored var visionOSAudioProcessingModule: RTCDefaultAudioProcessingModule?
    @ObservationIgnored let visionOSCapturePostProcessor = VisionOSCapturePostProcessor()
#endif
    @ObservationIgnored var videoTrack: RTCVideoTrack?
    @ObservationIgnored var isVideoRendererAttached = false
    @ObservationIgnored var isVideoRenderingPaused = false
    @ObservationIgnored var statsPollingEnabled = false
    @ObservationIgnored var statsPollInterval: TimeInterval = 2.0
    @ObservationIgnored var localAudioTrack: RTCAudioTrack?
    @ObservationIgnored var localAudioSender: RTCRtpSender?
    @ObservationIgnored var factory: RTCPeerConnectionFactory?
    @ObservationIgnored var connectionTimer: Timer?

    @ObservationIgnored var lastConnectedDevice: KVMDevice?

#if os(macOS)
    @ObservationIgnored var configuredAudioDeviceUIDs: (input: String, output: String)?
    @ObservationIgnored var configuredCustomAudioDeviceForSystemDefault: Bool?
    @ObservationIgnored var customAudioDevice: WebRTCAudioDevice?
    @ObservationIgnored var audioPropertyListenerContext: UnsafeMutableRawPointer?
    @ObservationIgnored var observedAudioDeviceIDs: Set<AudioDeviceID> = []
    @ObservationIgnored var audioDeviceChangeDebounceTask: Task<Void, Never>?
    @ObservationIgnored var audioHotSwapFallbackTask: Task<Void, Never>?
    @ObservationIgnored let audioInputDeviceUIDDefaultsKey = "overlook.audio.inputDeviceUID"
    @ObservationIgnored let audioOutputDeviceUIDDefaultsKey = "overlook.audio.outputDeviceUID"
#endif

    @ObservationIgnored var videoRTPTracker = InboundRTPTracker()
    @ObservationIgnored var audioRTPTracker = InboundRTPTracker()

    @ObservationIgnored nonisolated let streamHealthState = Mutex(StreamHealthState())
    @ObservationIgnored var connectedIceTime: CFTimeInterval?
    @ObservationIgnored var streamHealthTimer: Timer?

    @ObservationIgnored let streamStallThresholdSeconds: CFTimeInterval = 3.0
    @ObservationIgnored let initialFrameTimeoutSeconds: CFTimeInterval = 5.0

    @ObservationIgnored var signalingSession: URLSession?
    @ObservationIgnored var webSocketTask: URLSessionWebSocketTask?

    @ObservationIgnored var janusSessionId: Int?
    @ObservationIgnored var janusHandleId: Int?
    @ObservationIgnored var janusAudioHandleId: Int?
    @ObservationIgnored var janusKeepAliveTimer: Timer?
    @ObservationIgnored var janusWaiters: [String: CheckedContinuation<SendableBox<[String: Any]>, Error>] = [:]
    @ObservationIgnored var pendingAudioAttachTransactions: Set<String> = []

    @ObservationIgnored let makeVideoView: @MainActor () -> VideoRendererView?
    @ObservationIgnored let requestMicrophoneAccess: () async -> Bool

    public override convenience init() {
        self.init(makeVideoView: { nil })
    }

    public convenience init(makeVideoView: @escaping @MainActor () -> VideoRendererView?) {
        self.init(
            audioDefaults: .standard,
            useCustomAudioDeviceForSystemDefault: true,
            makeVideoView: makeVideoView,
            requestMicrophoneAccess: Self.ensureMicrophoneAccess
        )
    }

    public convenience init(
        useCustomAudioDeviceForSystemDefault: Bool,
        audioDefaults: UserDefaults = .standard,
        makeVideoView: @escaping @MainActor () -> VideoRendererView? = { nil }
    ) {
        self.init(
            audioDefaults: audioDefaults,
            useCustomAudioDeviceForSystemDefault: useCustomAudioDeviceForSystemDefault,
            makeVideoView: makeVideoView,
            requestMicrophoneAccess: Self.ensureMicrophoneAccess
        )
    }

    public init(
        audioDefaults: UserDefaults = .standard,
        useCustomAudioDeviceForSystemDefault: Bool = true,
        makeVideoView: @escaping @MainActor () -> VideoRendererView? = { nil },
        requestMicrophoneAccess: @escaping () async -> Bool
    ) {
        self.audioDefaults = audioDefaults
        self.featureFlags = AudioFeatureFlags.load(from: audioDefaults)
        self.useCustomAudioDeviceForSystemDefault = useCustomAudioDeviceForSystemDefault
        self.audioSettings = ConnectionAudioSettings(defaults: audioDefaults)
        self.makeVideoView = makeVideoView
        self.requestMicrophoneAccess = requestMicrophoneAccess
        super.init()
    }

    isolated deinit {
        connectionTimer?.invalidate()
        connectionTimer = nil
        streamHealthTimer?.invalidate()
        streamHealthTimer = nil
        janusKeepAliveTimer?.invalidate()
        janusKeepAliveTimer = nil
        audioRecoveryTask?.cancel()
        audioRecoveryTask = nil
        webSocketTask?.cancel()
        webSocketTask = nil
        signalingSession?.invalidateAndCancel()
        signalingSession = nil
#if os(macOS)
        stopAudioDeviceChangeMonitoring()
        if let customAudioDevice {
            _ = customAudioDevice.terminateDevice()
            self.customAudioDevice = nil
        }
#elseif os(iOS) || os(visionOS)
        if hasRegisteredNativeAudioDelegates {
            RTCAudioSession.sharedInstance().remove(self)
            hasRegisteredNativeAudioDelegates = false
        }
        clearAudioPeer(deactivateNativeSession: true)
#endif
    }

    private func setupWebRTC() {
        _ = RTCInitializeSSL()
#if os(visionOS)
        if !hasRegisteredNativeAudioDelegates {
            RTCAudioSession.sharedInstance().add(self)
            hasRegisteredNativeAudioDelegates = true
        }
        if factory == nil {
            // Keep the native audio unit off until playback or a permitted mic is requested.
            RTCAudioSession.sharedInstance().useManualAudio = true
            let mode = preferredAudio.noiseCancellationMode
            let effectiveMode = AudioCapturePipelineFactory.effectiveNoiseCancellationMode(mode, flags: featureFlags)
            let apmConfig = RTCAudioProcessingConfig()
            apmConfig.isNoiseSuppressionEnabled = (effectiveMode == .webrtcNS)
            let apm = RTCDefaultAudioProcessingModule(
                config: apmConfig,
                capturePostProcessingDelegate: visionOSCapturePostProcessor,
                renderPreProcessingDelegate: nil
            )
            visionOSAudioProcessingModule = apm
            applyVisionOSNoiseCancellationMode(mode)

            let decoderFactory = RTCDefaultVideoDecoderFactory()
            let visionFactory = RTCPeerConnectionFactory(
                audioDeviceModuleType: .audioEngine,
                bypassVoiceProcessing: false,
                encoderFactory: nil,
                decoderFactory: decoderFactory,
                audioProcessingModule: apm
            )
            visionFactory.audioDeviceModule.observer = self
            visionFactory.audioDeviceModule.duckingLevel = .min
            factory = visionFactory
        }
#elseif os(iOS)
        if !hasRegisteredNativeAudioDelegates {
            RTCAudioSession.sharedInstance().add(self)
            hasRegisteredNativeAudioDelegates = true
        }
        if factory == nil {
            // Keep the native audio unit off until playback or a permitted mic is requested.
            RTCAudioSession.sharedInstance().useManualAudio = true
            factory = RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: RTCDefaultVideoDecoderFactory())
        }
#elseif os(macOS)
        rebuildMacOSAudioFactoryIfNeeded(force: false)
#endif
        if videoView == nil {
            videoView = makeVideoView()
        }
    }

    public func connect(to device: KVMDevice, turnCredentials: GLKVMTurnCredentials? = nil) async throws {
        isStreamPausedForBackground = false
        if peerConnection != nil || webSocketTask != nil { disconnect() }
        let generation = streamGeneration
        selectAudioDevice(device)
        lastConnectedDevice = device
#if os(iOS) || os(visionOS)
        persistedPreferredInputUID = preferredAudio.preferredInputUID
#endif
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
        hasReceivedVideoFrame = false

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

    public func reconnect(to device: KVMDevice, turnCredentials: GLKVMTurnCredentials? = nil) async {
        guard !Task.isCancelled else { return }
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

    func setIfChanged<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<WebRTCManager, T>, to value: T) {
        if self[keyPath: keyPath] != value {
            self[keyPath: keyPath] = value
        }
    }

    public func sendInputEvent(_ event: InputEvent) {
    }

#if os(macOS)
    public func pauseStreamForBackground() async {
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

    public func resumeStreamFromBackground(turnCredentials: GLKVMTurnCredentials? = nil) async {
        guard isStreamPausedForBackground, let device = lastConnectedDevice else { return }
        isStreamPausedForBackground = false
        await reconnect(to: device, turnCredentials: turnCredentials)
    }
#endif

    public func disconnect(endingSession: Bool = false) {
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
        audioNeedsReconcile = false
        audioRecoveryTask?.cancel()
        audioRecoveryTask = nil
        audioRecoveryAttempt = 0
        audioSetupStartTimeNs = nil
        pendingAudioAttachTransactions.removeAll()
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

        detachVideoRenderer()
        videoTrack = nil

        peerConnection?.close()
        peerConnection = nil

        clearAudioPeer(deactivateNativeSession: true)
        audioTelemetry = AudioPipelineTelemetry()

        videoView = nil
        setIfChanged(\.isConnected, to: false)
        setIfChanged(\.isConnecting, to: false)
        setIfChanged(\.hasEverConnectedToStream, to: false)
        setIfChanged(\.hasReceivedVideoFrame, to: false)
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
        }
    }
}

// MARK: - RTCPeerConnectionDelegate
extension WebRTCManager: RTCPeerConnectionDelegate {
    nonisolated public func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}

    nonisolated public func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}

    nonisolated public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}

    nonisolated public func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}

    nonisolated public func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCIceConnectionState) {
        Task { @MainActor [weak self, weak peerConnection] in
            guard let self, let peerConnection else { return }
            if let audioPC = self.audioPeerConnection, peerConnection === audioPC {
                self.handleAudioIceConnectionStateChange(stateChanged)
                return
            }
            // Drive UI connection state from the video peer connection only.
            // Audio may connect/disconnect independently when split into a separate PeerConnection.
            guard let videoPC = self.peerConnection, peerConnection === videoPC else {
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
                self.reconcilePendingAudioAfterConnectIfNeeded()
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

    nonisolated public func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCIceGatheringState) {
        Task { @MainActor [weak self, weak peerConnection] in
            guard let self, let peerConnection, stateChanged == .complete,
                  let handleId = self.janusHandleID(for: peerConnection) else { return }
            try? await self.sendJanusTrickleCompleted(handleId: handleId)
        }
    }

    nonisolated public func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let sdp = candidate.sdp
        let sdpMid = candidate.sdpMid
        let sdpMLineIndex = candidate.sdpMLineIndex
        Task { @MainActor [weak self, weak peerConnection] in
            guard let self, let peerConnection,
                  let handleId = self.janusHandleID(for: peerConnection) else { return }
            do {
                try await self.sendJanusTrickleCandidate(sdp: sdp, sdpMid: sdpMid, sdpMLineIndex: sdpMLineIndex, handleId: handleId)
            } catch {
                print("Failed to send Janus ICE candidate: \(error)")
            }
        }
    }

    nonisolated public func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    nonisolated public func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    nonisolated public func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams: [RTCMediaStream]) {
        let trackBox = SendableBox(value: rtpReceiver.track)
        Task { @MainActor [weak self, weak peerConnection] in
            guard let self, let peerConnection else { return }
            if let audioPC = self.audioPeerConnection,
               peerConnection === audioPC,
               let track = trackBox.value as? RTCAudioTrack {
                track.isEnabled = self.audioEnabled
                track.source.volume = self.playbackVolume
                return
            }
            guard let videoPC = self.peerConnection, peerConnection === videoPC else { return }
            guard let track = trackBox.value as? RTCVideoTrack else { return }
            self.setVideoTrack(track)
        }
    }
}

// MARK: - Supporting Types
public enum WebRTCError: Error {
    case factoryNotInitialized
    case invalidSignalingURL
    case signalingConnectionLost
    case signalingRejected(statusCode: Int)
    case peerConnectionFailed

    /// Text for the main window and the menu bar alert when the video connection could not be set up.
    public static func connectFailureMessage(for error: Error) -> String {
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

public struct InputMessage: Codable, Sendable {
    public let type: String
    public let timestamp: TimeInterval?

    public init(type: String, timestamp: TimeInterval? = nil) {
        self.type = type
        self.timestamp = timestamp
    }
}

#else

@Observable
@MainActor
public final class WebRTCManager: NSObject, InputTransport {
    public var isConnected = false
    public var isConnecting = false
    public var hasEverConnectedToStream = false
    public var hasReceivedVideoFrame = false
    public var isStreamStalled = false
    public private(set) var isStreamPausedForBackground = false
    public var lastDisconnectReason: String?
    public var lastVideoFrameAgeSeconds: Int?
    public var latency: Int = 0
    public var inboundVideoCodec: String?
    public var inboundVideoDecoder: String?
    public var currentFrame: CVPixelBuffer?
    public var ocrFrameSequence: UInt64 { 0 }
    public var audioEnabled = false
    public var micEnabled = false

    public func setStatsPollingEnabled(_ enabled: Bool) {}

    public func setStatsPollInterval(_ interval: TimeInterval) {}

    public func setVideoRenderingPaused(_ paused: Bool) {}

    public func pauseStreamForBackground() async {
        guard !isStreamPausedForBackground else { return }
        isStreamPausedForBackground = true
        isConnected = false
        isConnecting = false
        inboundVideoCodec = nil
        inboundVideoDecoder = nil
    }

    public func resumeStreamFromBackground(turnCredentials: GLKVMTurnCredentials? = nil) async {
        guard isStreamPausedForBackground else { return }
        isStreamPausedForBackground = false
    }

    public func connect(to device: KVMDevice, turnCredentials: GLKVMTurnCredentials? = nil) async throws {
        isStreamPausedForBackground = false
        isConnected = false
        hasReceivedVideoFrame = false
    }

    public func reconnect(to device: KVMDevice, turnCredentials: GLKVMTurnCredentials? = nil) async {
        guard !Task.isCancelled else { return }
        disconnect()
    }

    public func sendInputEvent(_ event: InputEvent) {
    }

    public func disconnect() {
        isConnected = false
        isConnecting = false
        hasEverConnectedToStream = false
        hasReceivedVideoFrame = false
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
