import Foundation
#if canImport(CoreVideo)
import CoreVideo
#endif
import QuartzCore
#if canImport(WebRTC) || canImport(LiveKitWebRTC)
#if canImport(WebRTC)
@preconcurrency import WebRTC
#else
@preconcurrency import LiveKitWebRTC
#endif

struct SendableBox<T>: @unchecked Sendable {
    let value: T
}

struct WeakBox<T: AnyObject>: @unchecked Sendable {
    weak var value: T?
}

struct StreamHealthState: Sendable {
    var renderFrameSink: (@Sendable (RTCVideoFrame) -> Void)?
    var rendererAttachmentID: UUID?
    var renderedVideoSize: CGSize?
    var isVideoSizePublicationPending = false
    var hasPublishedFirstFrame = false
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
        hasPublishedFirstFrame = false
        lastVideoFrameTime = nil
        fpsWindowStartTime = 0
        fpsFrameCount = 0
        lastFpsPublishTime = 0
        lastPublishedFps = nil
        currentFrameBox = nil
    }
}

struct InboundRTPTracker {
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

struct InboundRTPStats {
    let kbps: Int?
    let playoutDelayMs: Int?
    let jitterMs: Int?
    let decodeMs: Int?
    let packetsLost: Int?
    let roundTripTimeMs: Int?
    let codec: String?
    let decoderImplementation: String?
}

extension WebRTCManager {
    func setLastVideoFrameTime(_ time: CFTimeInterval?) {
        streamHealthState.withLock { $0.lastVideoFrameTime = time }
    }

    func getLastVideoFrameTime() -> CFTimeInterval? {
        streamHealthState.withLock { $0.lastVideoFrameTime }
    }

    public func setFrameCaptureEnabled(_ enabled: Bool) {
        streamHealthState.withLock { state in
            state.isFrameCaptureEnabled = enabled
            if !enabled {
                state.currentFrameBox = nil
            }
        }
    }

    public func setStatsPollingEnabled(_ enabled: Bool) {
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

    public func setStatsPollInterval(_ interval: TimeInterval) {
        guard abs(statsPollInterval - interval) > 0.01 else { return }
        statsPollInterval = interval
        if statsPollingEnabled && peerConnection != nil {
            startLatencyMonitoring()
        }
    }

    public func setVideoRenderingPaused(_ paused: Bool) {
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
        updateVideoRendererAttachment()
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

    func setVideoTrack(_ track: RTCVideoTrack) {
        detachVideoRenderer()
        videoTrack = track
        updateVideoRendererAttachment()
    }

    func updateVideoRendererAttachment() {
        guard !isVideoRenderingPaused, let videoTrack else {
            detachVideoRenderer()
            return
        }
        guard !isVideoRendererAttached else { return }
        // Share one WebRTC frame callback between stream health, OCR and display.
        let sink: (@Sendable (RTCVideoFrame) -> Void)?
        if let metalView = videoView as? MetalVideoView {
            sink = metalView.makeFrameSink()
        } else if let view = videoView {
            let weakView = WeakBox(value: view)
            sink = { frame in
                guard let renderer = weakView.value else { return }
                renderer.renderFrame(frame)
                if !Thread.isMainThread {
                    // Release the UIView/NSView reference on the main thread if this was the last strong ref.
                    let box = SendableBox(value: renderer)
                    DispatchQueue.main.async { _ = box.value }
                }
            }
        } else {
            sink = nil
        }
        streamHealthState.withLock { state in
            state.renderFrameSink = sink
            state.rendererAttachmentID = UUID()
        }
        isVideoRendererAttached = true
        videoTrack.add(self)
#if os(macOS)
        videoView?.needsLayout = true
        videoView?.needsDisplay = true
#endif
    }

    func detachVideoRenderer() {
        guard isVideoRendererAttached else { return }
        streamHealthState.withLock { state in
            state.renderFrameSink = nil
            state.rendererAttachmentID = nil
            state.renderedVideoSize = nil
            state.isVideoSizePublicationPending = false
        }
        videoTrack?.remove(self)
        isVideoRendererAttached = false
    }

    func startLatencyMonitoring() {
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

    func stopLatencyMonitoring() {
        connectionTimer?.invalidate()
        connectionTimer = nil
    }

    func startStreamHealthMonitoring() {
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

    func stopStreamHealthMonitoring() {
        streamHealthTimer?.invalidate()
        streamHealthTimer = nil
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

    func applyVideoStats(_ stats: InboundRTPStats?) {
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

    func applyAudioStats(_ stats: InboundRTPStats?) {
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
        guard videoStats != nil else {
            applyAudioStats(nil)
            return
        }

        guard let audioPeerConnection else {
            applyAudioStats(nil)
            return
        }

        let audioReport = await audioPeerConnection.statistics()
        guard !isStreamPausedForBackground, self.audioPeerConnection === audioPeerConnection else { return }
        let audioStats = parseInboundRTPStats(from: audioReport, mediaKind: "audio", now: CACurrentMediaTime(), tracker: &audioRTPTracker)
        applyAudioStats(audioStats)
    }
}

// MARK: - RTCVideoRenderer
extension WebRTCManager: RTCVideoRenderer {
    nonisolated public func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }

        let now = CACurrentMediaTime()
        let minInterval: CFTimeInterval = 0.5

        var renderFrameSink: (@Sendable (RTCVideoFrame) -> Void)?
        var sizePublicationAttachmentID: UUID?
        var firstFrameAttachmentID: UUID?
        let fpsToPublish: Double? = streamHealthState.withLock { state in
            guard !state.isVideoRenderingPaused, let attachmentID = state.rendererAttachmentID else { return nil }
            renderFrameSink = state.renderFrameSink
            state.lastVideoFrameTime = now
            if !state.hasPublishedFirstFrame {
                state.hasPublishedFirstFrame = true
                firstFrameAttachmentID = attachmentID
            }

            if renderFrameSink != nil,
               let size = Self.renderedVideoSize(for: frame), size != state.renderedVideoSize {
                state.renderedVideoSize = size
                if !state.isVideoSizePublicationPending {
                    state.isVideoSizePublicationPending = true
                    sizePublicationAttachmentID = attachmentID
                }
            }

            if state.isFrameCaptureEnabled,
               now - state.lastFrameCaptureTime >= minInterval,
               let cvBuffer = frame.buffer as? RTCCVPixelBuffer {
                state.lastFrameCaptureTime = now
                state.currentFrameBox = SendableBox(value: cvBuffer.pixelBuffer)
                state.ocrFrameSequence &+= 1
            }

            guard state.statsPollingEnabled else {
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

        renderFrameSink?(frame)
        if let attachmentID = firstFrameAttachmentID {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let matches = self.streamHealthState.withLock { $0.rendererAttachmentID == attachmentID }
                guard matches, !self.isVideoRenderingPaused, !self.isStreamPausedForBackground else { return }
                self.setIfChanged(\.hasReceivedVideoFrame, to: true)
                if self.isStreamStalled {
                    self.setIfChanged(\.isStreamStalled, to: false)
                    self.setIfChanged(\.lastDisconnectReason, to: nil)
                }
            }
        }
        if let attachmentID = sizePublicationAttachmentID {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let size = self.streamHealthState.withLock { state -> CGSize? in
                    guard state.rendererAttachmentID == attachmentID else { return nil }
                    state.isVideoSizePublicationPending = false
                    return state.renderedVideoSize
                }
                guard let size, !self.isVideoRenderingPaused, !self.isStreamPausedForBackground else { return }
                self.setIfChanged(\.videoSize, to: size)
            }
        }
        if let fpsToPublish {
            Task { @MainActor in
                guard self.statsPollingEnabled, !self.isVideoRenderingPaused, !self.isStreamPausedForBackground else { return }
                self.setIfChanged(\.inboundFps, to: fpsToPublish)
            }
        }
    }

    private nonisolated static func renderedVideoSize(for frame: RTCVideoFrame) -> CGSize? {
        var width = Int(frame.width)
        var height = Int(frame.height)
        if let buffer = frame.buffer as? RTCCVPixelBuffer {
            let pixels = buffer.pixelBuffer
            switch CVPixelBufferGetPixelFormatType(pixels) {
            case kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                 kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
                // Match MetalVideoView's visible crop, not the adapted RTC dimensions.
                let pixelWidth = CVPixelBufferGetWidth(pixels)
                let pixelHeight = CVPixelBufferGetHeight(pixels)
                guard pixelWidth > 0, pixelHeight > 0 else { return nil }
                let crop = MetalVideoView.visibleCrop(buffer, width: pixelWidth, height: pixelHeight)
                width = crop.width
                height = crop.height
            default:
                break // Metal uses the adapted dimensions on the planar conversion path.
            }
        }
        guard width > 0, height > 0 else { return nil }
        return MetalVideoView.rotatedDisplaySize(width: width, height: height, rotation: frame.rotation)
    }

    nonisolated public func setSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0,
              let attachmentID = streamHealthState.withLock({ $0.rendererAttachmentID }) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isVideoRenderingPaused, !self.isStreamPausedForBackground else { return }
            let canPublish = self.streamHealthState.withLock { state -> Bool? in
                guard state.rendererAttachmentID == attachmentID else { return nil }
                return state.renderedVideoSize == nil
            }
            guard let canPublish else { return }
            self.videoView?.setSize(size)
            // Once frames arrive, their visible dimensions supersede RTC's size hint.
            if canPublish { self.setIfChanged(\.videoSize, to: size) }
        }
    }
}
#endif
