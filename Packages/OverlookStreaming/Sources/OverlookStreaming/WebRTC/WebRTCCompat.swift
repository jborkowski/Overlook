#if os(visionOS)
@preconcurrency import LiveKitWebRTC

// LiveKitWebRTC prefixes every Objective-C symbol with `LK` so it can coexist with other WebRTC builds.
public typealias RTCDataChannel = LKRTCDataChannel
public typealias RTCIceCandidate = LKRTCIceCandidate
public typealias RTCIceConnectionState = LKRTCIceConnectionState
public typealias RTCIceGatheringState = LKRTCIceGatheringState
public typealias RTCMediaStream = LKRTCMediaStream
public typealias RTCPeerConnection = LKRTCPeerConnection
public typealias RTCPeerConnectionDelegate = LKRTCPeerConnectionDelegate
public typealias RTCRtpReceiver = LKRTCRtpReceiver
public typealias RTCSignalingState = LKRTCSignalingState
public typealias RTCVideoFrame = LKRTCVideoFrame
public typealias RTCVideoRenderer = LKRTCVideoRenderer

public typealias RTCAudioBuffer = LKRTCAudioBuffer
public typealias RTCAudioCustomProcessingDelegate = LKRTCAudioCustomProcessingDelegate
public typealias RTCAudioDeviceModule = LKRTCAudioDeviceModule
public typealias RTCAudioDeviceModuleDelegate = LKRTCAudioDeviceModuleDelegate
public typealias RTCAudioDeviceModuleType = LKRTCAudioDeviceModuleType
public typealias RTCAudioDuckingLevel = LKRTCAudioDuckingLevel
public typealias RTCAudioEngineAvailability = LKRTCAudioEngineAvailability
public typealias RTCAudioProcessingConfig = LKRTCAudioProcessingConfig
public typealias RTCAudioProcessingModule = LKRTCAudioProcessingModule
public typealias RTCAudioSession = LKRTCAudioSession
public typealias RTCAudioSessionConfiguration = LKRTCAudioSessionConfiguration
public typealias RTCAudioSessionDelegate = LKRTCAudioSessionDelegate
public typealias RTCAudioTrack = LKRTCAudioTrack
public typealias RTCConfiguration = LKRTCConfiguration
public typealias RTCCVPixelBuffer = LKRTCCVPixelBuffer
public typealias RTCDefaultAudioProcessingModule = LKRTCDefaultAudioProcessingModule
public typealias RTCDefaultVideoDecoderFactory = LKRTCDefaultVideoDecoderFactory
public typealias RTCIceServer = LKRTCIceServer
public typealias RTCMediaConstraints = LKRTCMediaConstraints
public typealias RTCPeerConnectionFactory = LKRTCPeerConnectionFactory
public typealias RTCPriority = LKRTCPriority
public typealias RTCRtpSender = LKRTCRtpSender
public typealias RTCRtpTransceiver = LKRTCRtpTransceiver
public typealias RTCRtpTransceiverDirection = LKRTCRtpTransceiverDirection
public typealias RTCSessionDescription = LKRTCSessionDescription
public typealias RTCSpeechActivityEvent = LKRTCSpeechActivityEvent
public typealias RTCStatisticsReport = LKRTCStatisticsReport
public typealias RTCVideoRotation = LKRTCVideoRotation
public typealias RTCVideoTrack = LKRTCVideoTrack
public typealias RTCYUVPlanarBuffer = LKRTCYUVPlanarBuffer

@discardableResult
func RTCInitializeSSL() -> Bool {
    LKRTCInitializeSSL()
}
#endif
