import SwiftUI
#if os(macOS)
import AppKit
#endif
#if canImport(CoreVideo)
import CoreVideo
#endif
import OverlookFoundation
import OverlookInput
import OverlookOCR
import OverlookStreaming

struct VideoSurfaceView: View {
    @Environment(WebRTCManager.self) var webRTCManager
    @Environment(InputManager.self) var inputManager
    @Environment(OCRManager.self) var ocrManager
#if os(macOS)
    @Environment(PowerProfile.self) var powerProfile
#elseif os(iOS) || os(visionOS)
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.scenePhase) private var scenePhase
#endif

    @Binding var isOCRModeEnabled: Bool
    @Binding var selectedText: String
    @Binding var isShowingOCRResult: Bool

    /// A Reconnect is in progress that the WebRTC manager does not know about yet.
    let isReconnecting: Bool
    let recoveryMessage: String?
    let isNoVideoSignal: Bool
    let isWakingDisplay: Bool

    /// When true, no input reaches the remote and dragging the video moves the window.
    let isViewOnly: Bool

    let onReconnect: () -> Void
    let onWakeDisplay: () -> Void
    @Binding var showsKeyboard: Bool
#if os(macOS)
    let isConnected: Bool
    let isCleanView: Bool
    @Binding var showsShortcutBar: Bool
#endif
#if os(visionOS)
    @Binding var pendingVirtualModifiers: UIKeyModifierFlags
    @Binding var nextPinchRightClick: Bool
#endif
#if os(iOS) || os(visionOS)
    @AppStorage(PadTouchMode.preferenceKey) private var padTouchModeRaw = PadTouchMode.defaultMode.rawValue
    @State private var isVisible = false
#endif

    @State private var ocrDragStart: CGPoint?
    @State private var ocrDragCurrent: CGPoint?
    @State private var ocrRegionsTask: Task<Void, Never>?
    @State private var selectionTask: Task<Void, Never>?
    @State private var selectionMessage: String?

    private var ocrSelectionRect: CGRect? {
        guard let start = ocrDragStart, let current = ocrDragCurrent else { return nil }
        let x = min(start.x, current.x)
        let y = min(start.y, current.y)
        let width = abs(start.x - current.x)
        let height = abs(start.y - current.y)
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private var isConnecting: Bool { webRTCManager.isConnecting || isReconnecting }

    private var backgroundResumeMessage: LocalizedStringKey {
#if os(iOS) || os(visionOS)
        "Video will resume automatically when you return to the viewer."
#else
        "Video will resume automatically when this window is visible again."
#endif
    }

    private var showsNoVideoSignalOverlay: Bool {
        ViewerShortcutBarVisibility.showsNoVideoSignalOverlay(
            isNoVideoSignal: isNoVideoSignal,
            isStreamPausedForBackground: webRTCManager.isStreamPausedForBackground,
            isGLKVMWebSocketLost: inputManager.isGLKVMWebSocketLost,
            signalingLost: webRTCManager.signalingLost,
            webRTCConnected: webRTCManager.isConnected
        )
    }

    private var showsRecoveryOverlay: Bool {
        ViewerShortcutBarVisibility.showsRecoveryOverlay(
            isNoVideoSignal: isNoVideoSignal,
            isStreamPausedForBackground: webRTCManager.isStreamPausedForBackground,
            isGLKVMWebSocketLost: inputManager.isGLKVMWebSocketLost,
            signalingLost: webRTCManager.signalingLost,
            webRTCConnected: webRTCManager.isConnected,
            hasEverConnectedToStream: webRTCManager.hasEverConnectedToStream,
            isStreamStalled: webRTCManager.isStreamStalled,
            isConnecting: isConnecting,
            recoveryMessage: recoveryMessage
        )
    }

    private var isOCRCaptureActive: Bool {
#if os(iOS) || os(visionOS)
        isOCRModeEnabled && !isShowingOCRResult && isEnabled && scenePhase == .active &&
            webRTCManager.isConnected && !showsRecoveryOverlay
#else
        isOCRModeEnabled
#endif
    }

#if os(iOS) || os(visionOS)
    private var isPadInputEnabled: Bool {
        isVisible && isEnabled && scenePhase == .active && !isViewOnly && !isOCRModeEnabled && !isShowingOCRResult &&
            webRTCManager.isConnected && !webRTCManager.isStreamPausedForBackground && !showsRecoveryOverlay
    }
#endif

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black

                if let videoView = webRTCManager.videoView {
#if os(visionOS)
                    PadInputView(
                        videoView: videoView,
                        videoSize: currentVideoSize(),
                        inputManager: inputManager,
                        isInputEnabled: isPadInputEnabled,
                        isKeyboardCaptureEnabled: inputManager.isKeyboardCaptureEnabled,
                        touchMode: PadTouchMode.resolved(padTouchModeRaw),
                        showsKeyboard: $showsKeyboard,
                        pendingModifiers: $pendingVirtualModifiers,
                        nextPinchRightClick: $nextPinchRightClick
                    )
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .allowsHitTesting(isPadInputEnabled)
#elseif os(iOS)
                    PadInputView(
                        videoView: videoView,
                        videoSize: currentVideoSize(),
                        inputManager: inputManager,
                        isInputEnabled: isPadInputEnabled,
                        isKeyboardCaptureEnabled: inputManager.isKeyboardCaptureEnabled,
                        touchMode: PadTouchMode.resolved(padTouchModeRaw),
                        showsKeyboard: $showsKeyboard
                    )
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .allowsHitTesting(isPadInputEnabled)
#elseif os(macOS)
                    VideoViewRepresentable(
                        videoView: videoView,
                        videoSize: currentVideoSize(),
                        momentumEnabled: inputManager.usesMomentumScrolling,
                        // OCR selection takes precedence over moving the window.
                        isWindowDragEnabled: isViewOnly && !isOCRModeEnabled,
                        isMouseMoveEnabled: !isOCRModeEnabled && !isViewOnly,
                        onMouseMove: { pointInView, deltaInView in
                            guard !isOCRModeEnabled, !isViewOnly else { return }
                            inputManager.handleVideoMouseMove(
                                pointInView: pointInView,
                                deltaInView: deltaInView,
                                viewSize: geometry.size,
                                videoSize: currentVideoSize()
                            )
                        },
                        onMouseButton: { button, isDown, pointInView in
                            guard !isOCRModeEnabled, !isViewOnly else { return }
                            if inputManager.usesExclusiveKeyboard && !inputManager.hasExclusiveControl {
                                if button == .left, isDown, !isReconnecting,
                                   let window = NSApp.currentEvent?.window {
                                    inputManager.grabVideoInput(in: window)
                                }
                                return
                            }
                            inputManager.handleVideoMouseButton(
                                button: button,
                                isDown: isDown,
                                pointInView: pointInView,
                                viewSize: geometry.size,
                                videoSize: currentVideoSize()
                            )
                        },
                        onScrollWheel: { delta, inverted in
                            guard !isOCRModeEnabled, !isViewOnly else { return }
                            inputManager.handleMacMouseScroll(deltaX: delta.x, deltaY: delta.y,
                                                              isDirectionInvertedFromDevice: inverted)
                        }
                    )
                        .frame(width: geometry.size.width, height: geometry.size.height)
#endif
                } else if webRTCManager.isStreamPausedForBackground {
                    Color.black
                } else if let failure = webRTCManager.connectFailureMessage, recoveryMessage == nil {
                    statusCard {
                        Text("Video Connection Failed")
                            .font(.headline)

                        Text(failure)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 420)

                        Button("Reconnect") {
                            onReconnect()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                } else {
                    Text("No Video Stream")
                        .foregroundColor(.white)
                }

                if isOCRModeEnabled {
                    OCRSelectionOverlay(
                        regions: ocrManager.recognizedRegions,
                        selectionRectInView: ocrSelectionRect,
                        viewSize: geometry.size,
                        videoSize: currentVideoSize()
                    )
                }

                if isOCRModeEnabled {
                    Color.clear
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    if ocrDragStart == nil {
                                        ocrDragStart = value.startLocation
                                    }
                                    ocrDragCurrent = value.location
                                }
                                .onEnded { value in
                                    let location = value.location
                                    let start = ocrDragStart ?? value.startLocation
                                    let dx = location.x - start.x
                                    let dy = location.y - start.y
                                    let distance = hypot(dx, dy)

                                    if distance < 8 {
                                        performOCR(at: location, in: geometry)
                                    } else if let rect = ocrSelectionRect, rect.width > 4, rect.height > 4 {
                                        performOCR(inViewRect: rect, in: geometry)
                                    }

                                    ocrDragStart = nil
                                    ocrDragCurrent = nil
                                }
                        )
                    HStack(spacing: 10) {
                        Label(selectionMessage ?? "Drag over text to copy", systemImage: "text.viewfinder")
                        Button("Cancel") { isOCRModeEnabled = false }
                            .keyboardShortcut(.cancelAction)
                    }
                    .font(.callout).padding(8)
                    .background(overlaySurface(.regularMaterial), in: RoundedRectangle(cornerRadius: 8))
                    .padding(10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                }

#if os(macOS)
                if inputManager.usesExclusiveKeyboard, !isViewOnly, !isOCRModeEnabled,
                   webRTCManager.isConnected, !webRTCManager.isStreamStalled,
                   !webRTCManager.isStreamPausedForBackground,
                   !inputManager.isGLKVMWebSocketLost, !isReconnecting,
                   inputManager.hasExclusiveControl {
                    CaptureFrame()
                }
                if ViewerShortcutBarVisibility.showsBar(
                    isConnected: isConnected && webRTCManager.isConnected,
                    isCleanView: isCleanView,
                    isOCRModeEnabled: isOCRModeEnabled,
                    showsRecoveryOverlay: showsRecoveryOverlay,
                    isStreamPausedForBackground: webRTCManager.isStreamPausedForBackground,
                    showsShortcutBar: showsShortcutBar
                ) {
                    ViewerShortcutBar(availableWidth: geometry.size.width, isViewOnly: isViewOnly)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                } else if ViewerShortcutBarVisibility.showsReleaseEscapeHatch(
                    isConnected: isConnected && webRTCManager.isConnected,
                    isOCRModeEnabled: isOCRModeEnabled,
                    showsRecoveryOverlay: showsRecoveryOverlay,
                    isStreamPausedForBackground: webRTCManager.isStreamPausedForBackground,
                    showsShortcutBar: showsShortcutBar,
                    isViewOnly: isViewOnly,
                    usesExclusiveKeyboard: inputManager.usesExclusiveKeyboard,
                    hasExclusiveControl: inputManager.hasExclusiveControl
                ) {
                    ViewerShortcutReleasePill()
                        .padding(10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                }
#endif
                if webRTCManager.isStreamPausedForBackground {
                    statusCard(centered: true) {
                        Text("Stream paused to save power")
                            .font(.headline)

                        Text(backgroundResumeMessage)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 360)

                        Button("Resume") {
                            onReconnect()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isConnecting)
                    }
                } else if showsNoVideoSignalOverlay {
                    statusCard(centered: true) {
                        Text("No HDMI Signal")
                            .font(.headline)

                        Text("The remote device may be asleep.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 360)

                        HStack(spacing: 10) {
                            Button(isWakingDisplay ? "Waking Display…" : "Wake Display") {
                                onWakeDisplay()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isViewOnly || isWakingDisplay)

                            Button("Reconnect") {
                                onReconnect()
                            }
                            .buttonStyle(.bordered)
                            .disabled(isReconnecting)
                        }
                    }
                } else if showsRecoveryOverlay {
                    statusCard(centered: true) {
                        Text(recoveryMessage ?? (isConnecting ? "Connecting…" : "Connection Lost"))
                            .font(.headline)

                        if let reason = webRTCManager.lastDisconnectReason, !reason.isEmpty {
                            Text(reason)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }

                        if inputManager.isGLKVMWebSocketLost {
                            Text("Keyboard and mouse connection lost")
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }

                        if let age = webRTCManager.lastVideoFrameAgeSeconds, isConnecting == false {
                            Text("Last video frame: \(age)s ago")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        HStack(spacing: 10) {
                            Button("Reconnect") {
                                onReconnect()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isReconnecting || (webRTCManager.isConnecting && recoveryMessage == nil))

                            if !isViewOnly && !inputManager.isGLKVMWebSocketLost && webRTCManager.isStreamStalled {
                                Button(isWakingDisplay ? "Waking Display…" : "Wake Display") {
                                    onWakeDisplay()
                                }
                                .buttonStyle(.bordered)
                                .disabled(isWakingDisplay)
                            }
                        }
                    }
                }
            }
        }
        .onChange(of: isOCRCaptureActive) { _, enabled in
            setOCRMode(enabled)
        }
#if os(visionOS)
        .onChange(of: isPadInputEnabled) { _, enabled in
            if !enabled {
                nextPinchRightClick = false
                pendingVirtualModifiers = []
            }
        }
#endif
        .onAppear {
#if os(iOS) || os(visionOS)
            isVisible = true
#endif
            setOCRMode(isOCRCaptureActive)
        }
#if os(macOS)
        .onChange(of: isReconnecting) { _, reconnecting in
            if reconnecting { inputManager.releaseExclusiveControl(preservingPaste: true) }
        }
#endif
        .onDisappear {
#if os(macOS)
            inputManager.releaseExclusiveControl()
#elseif os(iOS) || os(visionOS)
            isVisible = false
#endif
            setOCRMode(false)
        }
    }

    private func overlaySurface(_ material: Material) -> AnyShapeStyle {
#if os(macOS)
        powerProfile.overlaySurface(material)
#else
        AnyShapeStyle(material)
#endif
    }

    @ViewBuilder
    private func statusCard<Content: View>(centered: Bool = false, @ViewBuilder content: () -> Content) -> some View {
        let card = VStack(spacing: 10, content: content)
            .padding(14)
            .background(overlaySurface(.ultraThinMaterial))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        if centered {
            card
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
        } else {
            card.padding()
        }
    }

    private func setOCRMode(_ enabled: Bool) {
        selectionTask?.cancel()
        selectionMessage = nil
        webRTCManager.setFrameCaptureEnabled(enabled)
        if enabled {
            // OCR takes over the surface and must not leave remote input held.
            inputManager.releaseHeldInput()
            ocrRegionsTask?.cancel()
            ocrRegionsTask = Task { @MainActor in
                var lastSequence: UInt64 = 0
                while !Task.isCancelled && isOCRModeEnabled {
                    let sequence = webRTCManager.ocrFrameSequence
#if os(macOS)
                    let canDetectRegions = !NSApp.isHidden
#else
                    let canDetectRegions = true
#endif
                    if canDetectRegions, sequence != lastSequence, let frame = webRTCManager.currentFrame {
                        lastSequence = sequence
                        _ = try? await ocrManager.detectTextRegions(in: frame)
                    }
                    try? await Task.sleep(for: .milliseconds(650), tolerance: .milliseconds(150))
                }
            }
        } else {
            ocrRegionsTask?.cancel()
            ocrRegionsTask = nil
            ocrDragStart = nil
            ocrDragCurrent = nil
            ocrManager.recognizedRegions = []
        }
    }

    private func currentVideoSize() -> CGSize? {
        if let size = webRTCManager.videoSize, size.width > 0, size.height > 0 {
            return size
        }

        guard let pixelBuffer = webRTCManager.currentFrame else {
            return nil
        }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        if width <= 0 || height <= 0 {
            return nil
        }
        return CGSize(width: width, height: height)
    }

    private func performOCR(at location: CGPoint, in geometry: GeometryProxy) {
        let normalized = inputManager.normalizePointInViewToVideo(
            pointInView: location,
            viewSize: geometry.size,
            videoSize: currentVideoSize()
        )
        let videoPoint = CGPoint(x: normalized.x, y: 1.0 - normalized.y)

        recognizeSelection {
            try await ocrManager.recognizeText(at: videoPoint, in: webRTCManager.currentFrame)
        }
    }

    private func performOCR(inViewRect rect: CGRect, in geometry: GeometryProxy) {
        let topLeft = CGPoint(x: rect.minX, y: rect.minY)
        let bottomRight = CGPoint(x: rect.maxX, y: rect.maxY)

        let n1 = inputManager.normalizePointInViewToVideo(
            pointInView: topLeft,
            viewSize: geometry.size,
            videoSize: currentVideoSize()
        )

        let n2 = inputManager.normalizePointInViewToVideo(
            pointInView: bottomRight,
            viewSize: geometry.size,
            videoSize: currentVideoSize()
        )

        let v1 = CGPoint(x: n1.x, y: 1.0 - n1.y)
        let v2 = CGPoint(x: n2.x, y: 1.0 - n2.y)

        let minX = max(0, min(v1.x, v2.x))
        let minY = max(0, min(v1.y, v2.y))
        let maxX = min(1, max(v1.x, v2.x))
        let maxY = min(1, max(v1.y, v2.y))

        let region = CGRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
        guard region.width > 0.001, region.height > 0.001 else { return }

        recognizeSelection {
            try await ocrManager.recognizeTextInRegion(region, in: webRTCManager.currentFrame)
        }
    }

    private func recognizeSelection(_ recognize: @escaping @MainActor () async throws -> String) {
        selectionTask?.cancel()
        selectionMessage = "Reading selection…"
        selectionTask = Task { @MainActor in
            do {
                let text = try await recognize()
                guard !Task.isCancelled, isOCRModeEnabled else { return }
                guard !text.isEmpty else { throw OCRError.noTextFound }
                selectionMessage = nil
                selectedText = text
                isShowingOCRResult = true
            } catch {
                guard !Task.isCancelled, isOCRModeEnabled else { return }
                selectionMessage = (error as? OCRError) == .noVideoFrame
                    ? "Waiting for video. Select the text again."
                    : "Couldn’t read this selection. Try a larger area."
            }
        }
    }
}

#if os(macOS)
struct VideoViewRepresentable: NSViewRepresentable {
    var gestures = ViewerGesturePreferences()
    let videoView: WebRTCManager.VideoRendererView
    let videoSize: CGSize?
    let momentumEnabled: Bool
    let isWindowDragEnabled: Bool
    let isMouseMoveEnabled: Bool
    let onMouseMove: (CGPoint, CGSize) -> Void
    let onMouseButton: (MouseButton, Bool, CGPoint) -> Void
    let onScrollWheel: (CGPoint, Bool) -> Void

    func makeNSView(context: Context) -> TrackingContainerView {
        TrackingContainerView()
    }

    func updateNSView(_ nsView: TrackingContainerView, context: Context) {
        nsView.isWindowDragEnabled = isWindowDragEnabled
        nsView.isMouseMoveEnabled = isMouseMoveEnabled
        nsView.onMouseMove = onMouseMove
        nsView.onMouseButton = onMouseButton
        nsView.onScrollWheel = onScrollWheel
        nsView.videoSize = videoSize
        nsView.scrollSpeed = gestures.scrollSpeed
        nsView.panWhenZoomed = gestures.panWhenZoomed
        nsView.middleSecondary = gestures.middleSecondary
        nsView.threeFingerDrag = gestures.threeFingerDrag
        nsView.momentumEnabled = momentumEnabled
        nsView.embedVideoViewIfNeeded(videoView)
    }
}

final class TrackingContainerView: NSView {
    var isWindowDragEnabled = false
    var isMouseMoveEnabled = true {
        didSet {
            guard isMouseMoveEnabled != oldValue else { return }
            if !isMouseMoveEnabled { resetZoom() }
            updateTrackingAreas()
        }
    }
    var onMouseMove: ((CGPoint, CGSize) -> Void)?
    var onMouseButton: ((MouseButton, Bool, CGPoint) -> Void)?
    var onScrollWheel: ((CGPoint, Bool) -> Void)?
    var scrollSpeed = 1.0
    var momentumEnabled = true
    var panWhenZoomed = true
    var middleSecondary = false
    var threeFingerDrag = false {
        didSet {
            guard oldValue != threeFingerDrag else { return }
            endMiddleDrag()
            allowedTouchTypes = threeFingerDrag ? [.indirect] : []
        }
    }
    var videoSize: CGSize? {
        didSet { if videoSize != oldValue { resetZoom() } }
    }
    private var secondaryButton = MouseButton.right
    private var lastTouchCenter: CGPoint?
    private var middleDragPoint: CGPoint?
    private var wheel = GestureWheel()
    private var viewport = ViewerViewport()
    private let canvas = NSView()

    private var trackingAreaRef: NSTrackingArea?

    private weak var embeddedVideoView: WebRTCManager.VideoRendererView?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        clipsToBounds = true
        addSubview(canvas)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        self
    }

    /// Clicks on the video always go to the remote, also where the video lies under the
    /// hidden title bar in clean view, instead of moving the window.
    override var mouseDownCanMoveWindow: Bool {
        false
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()

        if let trackingAreaRef {
            removeTrackingArea(trackingAreaRef)
            self.trackingAreaRef = nil
        }

        guard isMouseMoveEnabled else { return }

        let options: NSTrackingArea.Options = [
            .activeInKeyWindow,
            .inVisibleRect,
            .mouseMoved,
        ]
        let area = NSTrackingArea(rect: .zero, options: options, owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingAreaRef = area
    }

    func embedVideoViewIfNeeded(_ videoView: WebRTCManager.VideoRendererView) {
        guard embeddedVideoView !== videoView else { return }
        embeddedVideoView?.removeFromSuperview()
        embeddedVideoView = videoView

        videoView.removeFromSuperview()
        videoView.wantsLayer = true
        canvas.addSubview(videoView)
        resetZoom()
    }

    private func resetZoom() {
        endMiddleDrag()
        viewport = ViewerViewport()
        wheel = GestureWheel()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        viewport.update(in: bounds.size, video: videoSize)
        canvas.frame = bounds
        let size = CGSize(width: bounds.width / viewport.scale, height: bounds.height / viewport.scale)
        canvas.bounds = CGRect(x: bounds.midX - size.width / 2 - viewport.offset.x / viewport.scale,
                               y: bounds.midY - size.height / 2 + viewport.offset.y / viewport.scale,
                               width: size.width, height: size.height)
        embeddedVideoView?.frame = bounds
    }

    override func magnify(with event: NSEvent) {
        guard isMouseMoveEnabled, lastTouchCenter == nil, NSEvent.pressedMouseButtons == 0 else { return }
        viewport.update(factor: 1 + event.magnification, anchor: flippedPoint(from: event),
                        in: bounds.size, video: videoSize)
        needsLayout = true
    }

    override func smartMagnify(with event: NSEvent) {
        guard isMouseMoveEnabled, NSEvent.pressedMouseButtons == 0 else { return }
        if viewport.scale > 1 {
            resetZoom()
        } else {
            viewport.update(factor: 2, anchor: flippedPoint(from: event), in: bounds.size, video: videoSize)
            needsLayout = true
        }
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard isMouseMoveEnabled, middleDragPoint == nil else { return }
        emitMouseMove(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        endMiddleDrag()
        if isWindowDragEnabled, let window, !window.styleMask.contains(.fullScreen) {
            // View-only mode: a drag moves the window, a plain click does nothing.
            if window.isMovable {
                window.performDrag(with: event)
            } else {
                moveWindowByHand(window)
            }
            return
        }
        super.mouseDown(with: event)
        emitMouseButton(.left, isDown: true, with: event)
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        emitMouseButton(.left, isDown: false, with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        endMiddleDrag()
        super.rightMouseDown(with: event)
        secondaryButton = middleSecondary ? .middle : .right
        emitMouseButton(secondaryButton, isDown: true, with: event)
    }

    override func rightMouseUp(with event: NSEvent) {
        super.rightMouseUp(with: event)
        emitMouseButton(secondaryButton, isDown: false, with: event)
    }

    override func otherMouseDown(with event: NSEvent) {
        endMiddleDrag()
        super.otherMouseDown(with: event)
        guard event.buttonNumber == 2 else { return }
        emitMouseButton(.middle, isDown: true, with: event)
    }

    override func otherMouseUp(with event: NSEvent) {
        super.otherMouseUp(with: event)
        guard event.buttonNumber == 2 else { return }
        emitMouseButton(.middle, isDown: false, with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        super.mouseDragged(with: event)
        emitMouseMove(with: event)
    }

    override func rightMouseDragged(with event: NSEvent) {
        super.rightMouseDragged(with: event)
        emitMouseMove(with: event)
    }

    override func otherMouseDragged(with event: NSEvent) {
        super.otherMouseDragged(with: event)
        if event.buttonNumber == 2 { emitMouseMove(with: event) }
    }

    override func scrollWheel(with event: NSEvent) {
        guard isMouseMoveEnabled, lastTouchCenter == nil, momentumEnabled || event.momentumPhase.isEmpty else { return }
        var delta = CGPoint(x: event.scrollingDeltaX, y: event.scrollingDeltaY)
        if event.hasPreciseScrollingDeltas {
            if viewport.scale > 1 && panWhenZoomed && NSEvent.pressedMouseButtons == 0 {
                viewport.update(translation: CGPoint(x: delta.x, y: -delta.y), in: bounds.size, video: videoSize)
                needsLayout = true
                return
            }
            if event.phase.contains(.began) { wheel = GestureWheel() }
            delta = wheel.steps(for: delta, speed: scrollSpeed)
        }
        if delta != .zero { onScrollWheel?(delta, event.isDirectionInvertedFromDevice) }
    }

    private func threeFingerCenter(_ event: NSEvent) -> CGPoint? {
        guard threeFingerDrag, isMouseMoveEnabled, window?.isKeyWindow == true,
              NSEvent.pressedMouseButtons == 0 else { return nil }
        let touches = event.touches(matching: .touching, in: self)
        guard touches.count == 3 else { return nil }
        var center = CGPoint.zero
        for touch in touches {
            center.x += touch.normalizedPosition.x * touch.deviceSize.width / 3
            center.y -= touch.normalizedPosition.y * touch.deviceSize.height / 3
        }
        return center
    }

    override func touchesBegan(with event: NSEvent) {
        endMiddleDrag()
        lastTouchCenter = threeFingerCenter(event)
    }

    override func touchesMoved(with event: NSEvent) {
        guard let last = lastTouchCenter else { return }
        guard let center = threeFingerCenter(event), let window else { endMiddleDrag(); return }
        let dx = center.x - last.x
        let dy = center.y - last.y
        if middleDragPoint == nil {
            guard hypot(dx, dy) >= 4 else { return }
            let mouse = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            let start = CGPoint(x: mouse.x, y: bounds.height - mouse.y)
            guard viewport.videoRect(in: bounds.size, video: videoSize).contains(start) else { return }
            middleDragPoint = start
            onMouseButton?(.middle, true, viewport.unscaled(start, in: bounds.size))
        }
        guard let point = middleDragPoint else { return }
        let rect = viewport.videoRect(in: bounds.size, video: videoSize).intersection(bounds)
        let next = CGPoint(x: min(rect.maxX, max(rect.minX, point.x + dx * 2)),
                           y: min(rect.maxY, max(rect.minY, point.y + dy * 2)))
        onMouseMove?(viewport.unscaled(next, in: bounds.size), CGSize(width: next.x - point.x, height: next.y - point.y))
        lastTouchCenter = center
        middleDragPoint = next
    }

    override func touchesEnded(with event: NSEvent) { endMiddleDrag() }
    override func touchesCancelled(with event: NSEvent) { endMiddleDrag() }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        endMiddleDrag()
        super.viewWillMove(toWindow: newWindow)
    }

    private func endMiddleDrag() {
        lastTouchCenter = nil
        if let point = middleDragPoint {
            onMouseButton?(.middle, false, viewport.unscaled(point, in: bounds.size))
            middleDragPoint = nil
        }
    }

    /// Clean view makes the window non-movable, so that drags go to the remote. In view-only
    /// mode nothing goes to the remote, so the window follows the drag here instead.
    private func moveWindowByHand(_ window: NSWindow) {
        let startMouse = NSEvent.mouseLocation
        let startOrigin = window.frame.origin
        window.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: NSEvent.foreverDuration, mode: .eventTracking) { event, stop in
            guard let event, event.type == .leftMouseDragged else {
                stop.pointee = true
                return
            }
            let mouse = NSEvent.mouseLocation
            window.setFrameOrigin(NSPoint(x: startOrigin.x + mouse.x - startMouse.x, y: startOrigin.y + mouse.y - startMouse.y))
        }
    }

    private func flippedPoint(from event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: p.x, y: bounds.height - p.y)
    }

    private func emitMouseButton(_ button: MouseButton, isDown: Bool, with event: NSEvent) {
        onMouseButton?(button, isDown, viewport.unscaled(flippedPoint(from: event), in: bounds.size))
    }

    private func emitMouseMove(with event: NSEvent) {
        let delta = CGSize(width: event.deltaX, height: -event.deltaY)
        onMouseMove?(viewport.unscaled(flippedPoint(from: event), in: bounds.size), delta)
    }
}
#endif
