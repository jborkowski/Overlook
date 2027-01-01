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

typealias RTCAudioSession = LKRTCAudioSession
typealias RTCAudioSessionConfiguration = LKRTCAudioSessionConfiguration
typealias RTCAudioTrack = LKRTCAudioTrack
typealias RTCConfiguration = LKRTCConfiguration
typealias RTCCVPixelBuffer = LKRTCCVPixelBuffer
typealias RTCDefaultVideoDecoderFactory = LKRTCDefaultVideoDecoderFactory
typealias RTCIceServer = LKRTCIceServer
typealias RTCMediaConstraints = LKRTCMediaConstraints
typealias RTCPeerConnectionFactory = LKRTCPeerConnectionFactory
typealias RTCRtpSender = LKRTCRtpSender
typealias RTCSessionDescription = LKRTCSessionDescription
typealias RTCStatisticsReport = LKRTCStatisticsReport
typealias RTCVideoRotation = LKRTCVideoRotation
typealias RTCVideoTrack = LKRTCVideoTrack
typealias RTCYUVPlanarBuffer = LKRTCYUVPlanarBuffer
#endif
