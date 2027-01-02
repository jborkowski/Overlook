#if os(iOS) || os(visionOS)
import SwiftUI
import UIKit
import OverlookDevice
import OverlookFoundation
import OverlookInput
import OverlookStreaming
#if os(visionOS)
import GameController

@MainActor @Observable
final class VisionKeyboardStatus {
    var focused = false
    var activity = 0
}

extension UIWindow {
    var isActiveKeyboardWindow: Bool {
        // A visible scene can stay foregroundActive with its own key window behind another app.
        isKeyWindow && traitCollection.activeAppearance != .inactive &&
            windowScene?.activationState == .foregroundActive && UIApplication.shared.applicationState == .active
    }
}
#endif

struct PadInputView: UIViewRepresentable {
    var gestures = ViewerGesturePreferences()
    let videoView: WebRTCManager.VideoRendererView
    let videoSize: CGSize?
    let inputManager: InputManager
    let isInputEnabled: Bool
    let isKeyboardCaptureEnabled: Bool
    let touchMode: PadTouchMode
    @Binding var showsKeyboard: Bool
    #if os(visionOS)
    @Environment(VisionKeyboardStatus.self) private var keyboardStatus
    @Binding var pendingModifiers: UIKeyModifierFlags
    @Binding var nextPinchRightClick: Bool
    #endif

    func makeUIView(context: Context) -> PadInputContainerView {
        let view = PadInputContainerView()
        #if os(visionOS)
        view.keyboardStatus = keyboardStatus
        #endif
        return view
    }

    func updateUIView(_ view: PadInputContainerView, context: Context) {
        view.configure(
            videoView: videoView, videoSize: videoSize, inputManager: inputManager,
            isInputEnabled: isInputEnabled, isKeyboardCaptureEnabled: isKeyboardCaptureEnabled,
            touchMode: touchMode, gestures: gestures, showsKeyboard: showsKeyboard,
            onHideKeyboard: { showsKeyboard = false },
            pendingModifiers: {
                #if os(visionOS)
                return pendingModifiers
                #else
                return []
                #endif
            },
            onClearPendingModifiers: {
                #if os(visionOS)
                pendingModifiers = []
                #endif
            },
            nextPinchRightClick: {
                #if os(visionOS)
                return nextPinchRightClick
                #else
                return false
                #endif
            }(),
            onConsumeNextPinchRightClick: {
                #if os(visionOS)
                nextPinchRightClick = false
                #endif
            }
        )
    }

    static func dismantleUIView(_ view: PadInputContainerView, coordinator: ()) {
        view.disableInput()
    }
}

class PadKeyboardResponder: UIView {
    weak var inputOwner: PadInputContainerView?

    #if os(visionOS)
    private static weak var keyboardOwner: PadKeyboardResponder?

    override var canBecomeFirstResponder: Bool {
        Self.keyboardOwner === self && inputOwner?.canReceiveKeyboard == true
    }

    func claimKeyboard(renew: Bool) {
        guard inputOwner?.canReceiveKeyboard == true else { return }
        if isFirstResponder, !renew { return }
        if let previous = Self.keyboardOwner, previous !== self {
            guard previous.resignFirstResponder() else { return }
        }
        // The scene can retain its first responder after another app takes the system keyboard.
        if renew, isFirstResponder, !resignFirstResponder() { return }
        Self.keyboardOwner = self
        if !isFirstResponder, !becomeFirstResponder() { Self.keyboardOwner = nil }
        updateKeyboardStatus()
    }

    private func updateKeyboardStatus() {
        guard let status = inputOwner?.keyboardStatus else { return }
        // SwiftUI can replace the viewer or renew focus before the next run loop.
        DispatchQueue.main.async { [weak inputOwner] in
            let owner = Self.keyboardOwner
            let focused = owner?.inputOwner?.keyboardStatus === status &&
                owner?.isFirstResponder == true && owner?.inputOwner?.canReceiveKeyboard == true
            status.focused = focused
            if !focused { inputOwner?.hideSoftwareKeyboard() }
        }
    }
    #else
    override var canBecomeFirstResponder: Bool { inputOwner?.canReceiveKeyboard == true }
    #endif

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let wasFirstResponder = isFirstResponder
        let didResign = super.resignFirstResponder()
        #if os(visionOS)
        if didResign, Self.keyboardOwner === self {
            Self.keyboardOwner = nil
            updateKeyboardStatus()
        }
        #endif
        if wasFirstResponder, didResign { inputOwner?.releaseHardwareKeys() }
        return didResign
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = unhandledPresses(presses, isDown: true)
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = unhandledPresses(presses, isDown: false)
        if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = unhandledPresses(presses, isDown: false)
        if !unhandled.isEmpty { super.pressesCancelled(unhandled, with: event) }
    }

    private func unhandledPresses(_ presses: Set<UIPress>, isDown: Bool) -> Set<UIPress> {
        guard isFirstResponder, let inputOwner else { return presses }
        func isModifier(_ key: UIKey) -> Bool {
            KeyboardHID.keyCode(for: key.keyCode).map(RemoteKeyboardShortcut.isModifierKey) ?? false
        }
        let ordered = presses.sorted { lhs, rhs in
            guard let left = lhs.key else { return false }
            guard let right = rhs.key else { return true }
            let leftIsModifier = isModifier(left)
            let rightIsModifier = isModifier(right)
            if leftIsModifier != rightIsModifier { return leftIsModifier == isDown }
            return left.keyCode.rawValue < right.keyCode.rawValue
        }
        return Set(ordered.filter { press in
            guard let key = press.key else { return true }
            return !inputOwner.handleHardwareKey(key, isDown: isDown)
        })
    }
}

final class PadInputContainerView: PadKeyboardResponder, UIGestureRecognizerDelegate {
    private weak var videoView: UIView?
    private var videoSize: CGSize?
    private var inputManager: InputManager?
    private var isInputEnabled = false
    private var isKeyboardCaptureEnabled = false
    private var showsKeyboard = false
    private var onHideKeyboard: (() -> Void)?
    private var pinchAnchor: PinchAnchor?
    #if os(visionOS)
    var keyboardStatus: VisionKeyboardStatus?
    private lazy var actionMenu = UIEditMenuInteraction(delegate: self)
    private var menuDelayAfterRing: Duration = .seconds(1)
    private var pendingMenu: Task<Void, Never>?
    private var nextPinchRightClick = false
    private var pendingRightClickClear = false
    private var onConsumeNextPinchRightClick: (() -> Void)?
    #endif
    private let softwareKeyboard = PadSoftwareKeyboardResponder(frame: .zero)

    private var pointerModel = PadTouchPointerModel()
    #if os(iOS)
    private let lightHaptic = UIImpactFeedbackGenerator(style: .light)
    private let mediumHaptic = UIImpactFeedbackGenerator(style: .medium)
    #endif
    private let holdRingLayer = CAShapeLayer()
    private var activePulseLayers: [CAShapeLayer] = []

    private var heldKeys: [UIKey] = []
    private var pendingShortcutTask: Task<Void, Never>?
    private var pendingShortcutTaskID: UUID?
    private var pointerTouches: Set<UITouch> = []
    private var pointerButtons: [MouseButton] = []
    private var lastHoverPoint: CGPoint?
    private var relativeMoveRemainder = CGSize.zero
    private var wheel = GestureWheel()
    private var coasting: Task<Void, Never>?
    private var scrollSpeed = 1.0
    private var trackpadSpeed = 1.0
    private var middleSecondary = false
    private var panWhenZoomed = true
    private var viewport = ViewerViewport()
    private var lastZoomCenter = CGPoint.zero
    private var lastScrollTranslation = CGPoint.zero
    private var isPanningVideo = false
    #if os(visionOS)
    private var holdButton = MouseButton.right
    #else
    private var threeFingerDrag = true
    #endif
    private var touchScrollAnchor: CGPoint?

    private var longPressDragButton: MouseButton?
    private var lastLongPressPoint = CGPoint.zero
    private var lastLongPressTime: TimeInterval = 0

    private static let dragAllowableMovement: CGFloat = {
        #if os(visionOS)
        22
        #else
        14
        #endif
    }()

    private static let leftDragRingColor: UIColor = {
        #if os(visionOS)
        .systemBlue
        #else
        .tintColor
        #endif
    }()

    private static let defaultSpatialTouchKind: SpatialTouchKind = {
        #if os(visionOS)
        .indirect
        #else
        .direct
        #endif
    }()

    private(set) var spatialClickState = SpatialClickStateMachine(touchKind: PadInputContainerView.defaultSpatialTouchKind)
    private var lastSpatialTouchKind: SpatialTouchKind = PadInputContainerView.defaultSpatialTouchKind
    private var primarySpatialTouch: UITouch?
    private var lastPrimarySpatialPoint = CGPoint.zero
    private var doubleTapHoldTask: Task<Void, Never>?
    private var doubleTapDragLastPoint = CGPoint.zero
    private var doubleTapDragLastTime: TimeInterval = 0

    var windowIsKeyForTesting: Bool?
    var currentTimeForTesting: (() -> TimeInterval)?
    private var currentTime: TimeInterval { currentTimeForTesting?() ?? CACurrentMediaTime() }

    #if os(visionOS)
    private var isTouchDragging: Bool { longPressDragButton != nil || spatialClickState.isDoubleTapDragging || pendingMenu != nil }
    #else
    private var isTouchDragging: Bool { longPressDragButton != nil || spatialClickState.isDoubleTapDragging }
    #endif
    private var canReceiveInput: Bool { isInputEnabled && (windowIsKeyForTesting ?? (window?.isKeyWindow == true)) }
    fileprivate var canReceiveKeyboard: Bool {
        #if os(visionOS)
        guard windowIsKeyForTesting ?? (window?.isActiveKeyboardWindow == true) else { return false }
        #endif
        return canReceiveInput && isKeyboardCaptureEnabled
    }
    private var canReceiveMouse: Bool { canReceiveInput && inputManager?.isMouseCaptureEnabled == true }
    private var currentVideoRect: CGRect {
        viewport.videoRect(in: bounds.size, video: videoSize)
    }

    private lazy var hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover))
    private lazy var rightTap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
    private lazy var middleTap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
    lazy var touchMove = UIPanGestureRecognizer(target: self, action: #selector(handleTouchMove))
    lazy var touchDrag = UILongPressGestureRecognizer(target: self, action: #selector(handleTouchDrag))
    #if os(visionOS)
    private lazy var rightDrag = UILongPressGestureRecognizer(target: self, action: #selector(handleRightDrag))
    #else
    private lazy var middleDrag = UILongPressGestureRecognizer(target: self, action: #selector(handleMiddleDrag))
    #endif
    private lazy var zoom = UIPinchGestureRecognizer(target: self, action: #selector(handleZoom))
    private lazy var touchScroll = UIPanGestureRecognizer(target: self, action: #selector(handleScroll))
    private lazy var trackpadScroll = UIPanGestureRecognizer(target: self, action: #selector(handleScroll))
    private lazy var wheelScroll = UIPanGestureRecognizer(target: self, action: #selector(handleScroll))

    init() {
        super.init(frame: .zero)
        clipsToBounds = true
        isMultipleTouchEnabled = true
        inputOwner = self
        softwareKeyboard.inputOwner = self
        addSubview(softwareKeyboard)
        configureHoldRingLayer()

        #if os(visionOS)
        registerForTraitChanges([UITraitActiveAppearance.self]) { (view: PadInputContainerView, _) in
            if view.traitCollection.activeAppearance == .inactive { view.loseWindowFocus() }
        }
        addInteraction(UIPointerInteraction(delegate: self))
        addInteraction(actionMenu)
        let spatialTouchTypes: [NSNumber] = [
            NSNumber(value: UITouch.TouchType.direct.rawValue),
            NSNumber(value: UITouch.TouchType.indirect.rawValue),
        ]
        for gesture in [rightTap, middleTap, touchMove, touchDrag, rightDrag, touchScroll] as [UIGestureRecognizer] {
            gesture.allowedTouchTypes = spatialTouchTypes
        }
        #else
        let directTouch = NSNumber(value: UITouch.TouchType.direct.rawValue)
        for gesture in [rightTap, middleTap, touchMove, touchDrag, touchScroll] as [UIGestureRecognizer] {
            gesture.allowedTouchTypes = [directTouch]
        }
        middleDrag.allowedTouchTypes = [directTouch]
        middleDrag.numberOfTouchesRequired = 3
        middleDrag.allowableMovement = Self.dragAllowableMovement
        middleTap.require(toFail: middleDrag)
        #endif
        rightTap.numberOfTouchesRequired = 2
        middleTap.numberOfTouchesRequired = 3
        rightTap.require(toFail: middleTap)
        #if os(visionOS)
        rightDrag.numberOfTouchesRequired = 2
        rightDrag.allowableMovement = Self.dragAllowableMovement
        rightTap.require(toFail: rightDrag)
        #endif
        touchDrag.allowableMovement = Self.dragAllowableMovement
        touchMove.minimumNumberOfTouches = 1
        touchMove.maximumNumberOfTouches = 1
        touchMove.cancelsTouchesInView = false
        touchScroll.minimumNumberOfTouches = 2
        touchScroll.maximumNumberOfTouches = 2
        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        hover.cancelsTouchesInView = false
        // Scroll pans consume indirect scroll events, not pointer drags or finger pans.
        trackpadScroll.allowedTouchTypes = []
        trackpadScroll.allowedScrollTypesMask = .continuous
        wheelScroll.allowedTouchTypes = []
        wheelScroll.allowedScrollTypesMask = .discrete
        var gestures: [UIGestureRecognizer] = [hover, rightTap, middleTap, touchMove, touchDrag, zoom, touchScroll, trackpadScroll, wheelScroll]
        #if os(visionOS)
        gestures.append(rightDrag)
        #else
        gestures.append(middleDrag)
        #endif
        for gesture in gestures {
            gesture.delegate = self
            gesture.isEnabled = false
            addGestureRecognizer(gesture)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func configureHoldRingLayer() {
        let radius: CGFloat = 18
        let rect = CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2)
        holdRingLayer.path = UIBezierPath(ovalIn: rect).cgPath
        holdRingLayer.bounds = rect
        holdRingLayer.fillColor = Self.leftDragRingColor.withAlphaComponent(0.16).cgColor
        holdRingLayer.strokeColor = Self.leftDragRingColor.withAlphaComponent(0.9).cgColor
        holdRingLayer.lineWidth = 2.5
        holdRingLayer.zPosition = 100
        holdRingLayer.isHidden = true
    }

    private func showHoldRing(at point: CGPoint, color: UIColor) {
        if holdRingLayer.superlayer !== layer {
            layer.addSublayer(holdRingLayer)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        holdRingLayer.fillColor = color.withAlphaComponent(0.16).cgColor
        holdRingLayer.strokeColor = color.withAlphaComponent(0.9).cgColor
        holdRingLayer.position = point
        holdRingLayer.isHidden = false
        CATransaction.commit()
    }

    private func updateHoldRing(at point: CGPoint) {
        guard !holdRingLayer.isHidden else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        holdRingLayer.position = point
        CATransaction.commit()
    }

    private func hideHoldRing() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        holdRingLayer.isHidden = true
        CATransaction.commit()
        holdRingLayer.removeFromSuperlayer()
    }

    private func showTapPulse(at point: CGPoint, color: UIColor) {
        let radius: CGFloat = 16
        let rect = CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2)
        let ring = CAShapeLayer()
        ring.path = UIBezierPath(ovalIn: rect).cgPath
        ring.bounds = rect
        ring.position = point
        ring.fillColor = UIColor.clear.cgColor
        ring.strokeColor = color.withAlphaComponent(0.85).cgColor
        ring.lineWidth = 2.5
        ring.zPosition = 99
        layer.addSublayer(ring)
        activePulseLayers.append(ring)

        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.45
        scale.toValue = 1.45

        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0.9
        opacity.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [scale, opacity]
        group.duration = 0.28
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.fillMode = .forwards
        group.isRemovedOnCompletion = false

        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak ring] in
            guard let ring else { return }
            ring.removeFromSuperlayer()
            self?.activePulseLayers.removeAll { $0 === ring }
        }
        ring.add(group, forKey: "pulse")
        CATransaction.commit()
    }

    private func removeVisualFeedback() {
        hideHoldRing()
        for ring in activePulseLayers {
            ring.removeAllAnimations()
            ring.removeFromSuperlayer()
        }
        activePulseLayers.removeAll()
    }

    private func triggerLightHaptic() {
        #if os(iOS)
        lightHaptic.impactOccurred()
        #endif
    }

    private func triggerMediumHaptic() {
        #if os(iOS)
        mediumHaptic.impactOccurred()
        #endif
    }

    func configure(
        videoView: UIView, videoSize: CGSize?, inputManager: InputManager,
        isInputEnabled: Bool, isKeyboardCaptureEnabled: Bool, touchMode: PadTouchMode,
        gestures: ViewerGesturePreferences, showsKeyboard: Bool,
        onHideKeyboard: @escaping () -> Void,
        pendingModifiers: @escaping () -> UIKeyModifierFlags = { [] },
        onClearPendingModifiers: @escaping () -> Void = {},
        nextPinchRightClick: Bool = false,
        onConsumeNextPinchRightClick: @escaping () -> Void = {}
    ) {
        let videoChanged = self.videoView !== videoView
        let managerChanged = self.inputManager !== inputManager
        #if os(visionOS)
        softwareKeyboard.deferExternalModifierClear = true
        defer { softwareKeyboard.deferExternalModifierClear = false }
        let shouldFocus = !self.showsKeyboard && showsKeyboard
        if self.showsKeyboard && !showsKeyboard { resignKeyboard() }
        self.onConsumeNextPinchRightClick = onConsumeNextPinchRightClick
        if !nextPinchRightClick {
            pendingRightClickClear = false
            self.nextPinchRightClick = false
        } else if !pendingRightClickClear {
            self.nextPinchRightClick = true
        }
        softwareKeyboard.externalPendingModifiers = pendingModifiers
        softwareKeyboard.onClearExternalModifiers = onClearPendingModifiers
        if pendingModifiers().isEmpty {
            softwareKeyboard.resetPendingExternalModifierClear()
        }
        #else
        let shouldFocus = videoChanged || managerChanged || !self.isInputEnabled ||
            !self.isKeyboardCaptureEnabled || self.showsKeyboard != showsKeyboard
        #endif
        if videoChanged || managerChanged || pointerModel.mode != touchMode { releaseInput(deferCallbacks: true) }
        if videoChanged {
            self.videoView?.transform = .identity
            self.videoView?.removeFromSuperview()
            self.videoView = videoView
            videoView.isUserInteractionEnabled = false
            videoView.autoresizingMask = []
            insertSubview(videoView, at: 0)
        }
        if videoChanged || managerChanged || self.videoSize != videoSize || (self.isInputEnabled && !isInputEnabled) {
            if viewport.scale > 1 { updateViewport(factor: 1 / viewport.scale) }
            setNeedsLayout()
        }
        self.videoSize = videoSize
        self.inputManager = inputManager
        self.onHideKeyboard = onHideKeyboard
        self.showsKeyboard = showsKeyboard
        self.isKeyboardCaptureEnabled = isKeyboardCaptureEnabled
        self.isInputEnabled = isInputEnabled
        scrollSpeed = gestures.scrollSpeed
        trackpadSpeed = gestures.trackpadSpeed
        middleSecondary = gestures.middleSecondary
        panWhenZoomed = gestures.panWhenZoomed
        touchDrag.minimumPressDuration = gestures.dragDelay
        #if os(visionOS)
        menuDelayAfterRing = .seconds(gestures.menuDelayAfterRing)
        rightDrag.minimumPressDuration = gestures.dragDelay
        holdButton = gestures.middleHold ? .middle : .right
        #else
        middleDrag.minimumPressDuration = gestures.dragDelay
        threeFingerDrag = gestures.threeFingerDrag
        #endif
        pointerModel.mode = touchMode
        pointerModel.clamp(to: currentVideoRect)
        updateInputAvailability(shouldFocus: shouldFocus, deferCallbacks: true)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        videoView?.bounds = CGRect(origin: .zero, size: bounds.size)
        videoView?.center = CGPoint(x: bounds.midX, y: bounds.midY)
        updateViewport()
        let rect = currentVideoRect
        pointerModel.clamp(to: rect)
        if isTouchDragging, let pos = pointerModel.virtualPosition {
            updateHoldRing(at: pos)
        }
    }

    func disableInput() {
        isInputEnabled = false
        updateInputAvailability(shouldFocus: false)
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if let window, window !== newWindow {
            NotificationCenter.default.removeObserver(self, name: UIWindow.didBecomeKeyNotification, object: window)
            NotificationCenter.default.removeObserver(self, name: UIWindow.didResignKeyNotification, object: window)
            #if os(visionOS)
            NotificationCenter.default.removeObserver(self, name: UIScene.willDeactivateNotification, object: window.windowScene)
            NotificationCenter.default.removeObserver(self, name: UIApplication.willResignActiveNotification, object: nil)
            NotificationCenter.default.removeObserver(self, name: .GCKeyboardDidDisconnect, object: nil)
            #endif
            if window.isKeyWindow { inputManager?.cancelPaste() }
            releaseInput()
            resignKeyboard()
        }
        super.willMove(toWindow: newWindow)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(windowKeyStatusChanged(_:)), name: UIWindow.didBecomeKeyNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(windowKeyStatusChanged(_:)), name: UIWindow.didResignKeyNotification, object: window)
            #if os(visionOS)
            if let scene = window.windowScene {
                NotificationCenter.default.addObserver(self, selector: #selector(focusLost(_:)), name: UIScene.willDeactivateNotification, object: scene)
            }
            NotificationCenter.default.addObserver(self, selector: #selector(focusLost(_:)), name: UIApplication.willResignActiveNotification, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(focusLost(_:)), name: .GCKeyboardDidDisconnect, object: nil)
            #endif
        }
        updateWindowInput()
    }

    #if os(visionOS)
    @objc private func focusLost(_ notification: Notification) {
        if notification.name == .GCKeyboardDidDisconnect, !isFirstResponder, !softwareKeyboard.isFirstResponder { return }
        loseWindowFocus()
    }

    private func loseWindowFocus() {
        inputManager?.cancelPaste()
        releaseInput()
        resignKeyboard()
        hideSoftwareKeyboard()
    }
    #endif

    @objc private func windowKeyStatusChanged(_ notification: Notification) {
        if notification.name == UIWindow.didResignKeyNotification {
            inputManager?.cancelPaste()
            #if os(visionOS)
            hideSoftwareKeyboard()
            #endif
        }
        updateWindowInput()
    }

    private func updateWindowInput() {
        #if os(visionOS)
        updateInputAvailability(shouldFocus: false)
        #else
        updateInputAvailability(shouldFocus: true)
        #endif
    }

    private func updateInputAvailability(shouldFocus: Bool, deferCallbacks: Bool = false) {
        let enabled = canReceiveInput
        if !enabled { releaseInput(deferCallbacks: deferCallbacks) }
        isUserInteractionEnabled = enabled
        for gesture in gestureRecognizers ?? [] {
            #if os(iOS)
            if gesture === middleDrag {
                gesture.isEnabled = enabled && threeFingerDrag
                continue
            }
            #endif
            gesture.isEnabled = enabled
        }
        if !canReceiveKeyboard {
            resignKeyboard()
        } else if shouldFocus {
            focusKeyboard(renew: true)
        }
    }

    private func focusKeyboard(renew: Bool = false, modifiers: UIKeyModifierFlags? = nil) {
        guard canReceiveKeyboard else { return }
        #if os(visionOS)
        if renew, !heldKeys.isEmpty {
            let keyboardIdle = GCKeyboard.coalesced?.keyboardInput?.isAnyKeyPressed == false
            releaseStaleKeys(modifiers: modifiers, keyboardIdle: keyboardIdle)
        }
        let hasPendingModifier = softwareKeyboard.externalPendingModifiers?().isEmpty == false
        softwareKeyboard.claimKeyboard(renew: renew && heldKeys.isEmpty && !hasPendingModifier)
        #else
        let responder: PadKeyboardResponder = showsKeyboard ? softwareKeyboard : self
        if !responder.isFirstResponder { responder.becomeFirstResponder() }
        #endif
    }

    private func resignKeyboard() {
        pendingShortcutTask?.cancel()
        pendingShortcutTask = nil
        pendingShortcutTaskID = nil
        if softwareKeyboard.isFirstResponder { softwareKeyboard.resignFirstResponder() }
        if isFirstResponder { resignFirstResponder() }
        if !heldKeys.isEmpty { releaseHardwareKeys() }
    }

    #if os(visionOS)
    private func consumeNextPinchRightClick(deferCallback: Bool = false) {
        let shouldClearBinding = nextPinchRightClick || pendingRightClickClear
        nextPinchRightClick = false
        guard shouldClearBinding, let callback = onConsumeNextPinchRightClick else { return }
        if deferCallback {
            guard !pendingRightClickClear else { return }
            pendingRightClickClear = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingRightClickClear else { return }
                self.pendingRightClickClear = false
                callback()
            }
        } else {
            pendingRightClickClear = false
            callback()
        }
    }
    #endif

    private func releaseInput(deferCallbacks: Bool = false) {
        stopCoasting()
        cancelDoubleTapHoldTimer()
        pendingShortcutTask?.cancel()
        pendingShortcutTask = nil
        pendingShortcutTaskID = nil
        if !heldKeys.isEmpty || !pointerButtons.isEmpty || isTouchDragging {
            inputManager?.releaseHeldInput(preservingPaste: true)
        }
        heldKeys.removeAll()
        pointerButtons.removeAll()
        pointerTouches.removeAll()
        lastHoverPoint = nil
        relativeMoveRemainder = .zero
        wheel = GestureWheel()
        isPanningVideo = false
        touchScrollAnchor = nil
        longPressDragButton = nil
        primarySpatialTouch = nil
        spatialClickState.reset()
        pointerModel.resetDragGesture()
        removeVisualFeedback()
        softwareKeyboard.clearPendingModifiers(deferExternalCallback: deferCallbacks)
        pinchAnchor = nil
        #if os(visionOS)
        pendingMenu?.cancel()
        pendingMenu = nil
        actionMenu.dismissMenu()
        consumeNextPinchRightClick(deferCallback: deferCallbacks)
        #endif
    }

    func releaseHardwareKeys() {
        heldKeys.removeAll()
        inputManager?.releaseHeldInput(preservingPaste: true)
    }

    #if os(visionOS)
    private func releaseStaleKeys(modifiers: UIKeyModifierFlags?, keyboardIdle: Bool = false) {
        for index in heldKeys.indices.reversed() {
            let key = heldKeys[index]
            // A key-up can go to another app. Trust the click's own flags for Shift-click.
            if let modifiers, let code = KeyboardHID.keyCode(for: key.keyCode),
               let flag = KeyboardHID.modifier(forKeyCode: code) {
                guard !modifiers.contains(flag) else { continue }
            } else if !keyboardIdle { continue }
            heldKeys.remove(at: index)
            inputManager?.handleHardwareKey(key, isDown: false, modifiers: modifiers ?? [])
        }
    }
    #endif

    func handleHardwareKey(_ key: UIKey, isDown: Bool) -> Bool {
        guard let inputManager else { return false }
        if isDown {
            guard canReceiveKeyboard else { return false }
            #if os(visionOS)
            guard let code = KeyboardHID.keyCode(for: key.keyCode) else { return true }
            keyboardStatus?.activity &+= 1
            let isModifier = RemoteKeyboardShortcut.isModifierKey(code)
            if !isModifier {
                releaseStaleKeys(modifiers: key.modifierFlags)
            }
            let extraModifiers = isModifier ? [] : softwareKeyboard.takePendingModifiers()
            #else
            let extraModifiers: UIKeyModifierFlags = []
            #endif
            if !heldKeys.contains(where: { $0.keyCode == key.keyCode }) { heldKeys.append(key) }
            inputManager.handleHardwareKey(key, isDown: true, extraModifiers: extraModifiers)
            return true
        } else {
            guard let index = heldKeys.firstIndex(where: { $0.keyCode == key.keyCode }) else {
                return canReceiveKeyboard
            }
            heldKeys.remove(at: index)
            inputManager.handleHardwareKey(key, isDown: false)
            return true
        }
    }

    fileprivate func handleSoftwareText(_ text: String, modifiers: UIKeyModifierFlags) {
        guard canReceiveKeyboard, softwareKeyboard.isFirstResponder else { return }
        switch text {
        case "\n", "\r", "\r\n": sendSpecialKey(.keyboardReturnOrEnter, modifiers: modifiers)
        case "\t": sendSpecialKey(.keyboardTab, modifiers: modifiers)
        default:
            #if os(visionOS)
            keyboardStatus?.activity &+= 1
            #endif
            inputManager?.handleSoftwareText(text, modifiers: modifiers)
        }
    }

    fileprivate func sendSpecialKey(_ key: UIKeyboardHIDUsage, modifiers: UIKeyModifierFlags) {
        guard canReceiveKeyboard, softwareKeyboard.isFirstResponder else { return }
        #if os(visionOS)
        keyboardStatus?.activity &+= 1
        #endif
        inputManager?.sendSpecialKey(key, modifiers: modifiers)
    }

    fileprivate func canSendKeyChord(_ keys: [String]) -> Bool {
        guard canReceiveKeyboard, softwareKeyboard.isFirstResponder, let inputManager else { return false }
        return inputManager.canSendKeyChord(keys)
    }

    fileprivate func liveDeviceShortcutPresets() -> [RemoteShortcutPreset] {
        guard let shortcuts = inputManager?.deviceShortcuts else { return [] }
        return ViewerShortcutBarLayout.deviceShortcutPresets(from: shortcuts)
    }

    fileprivate func sendRemoteShortcutChord(_ keys: [String]) {
        guard canReceiveKeyboard, softwareKeyboard.isFirstResponder,
              let inputManager, !inputManager.isTypingPassword,
              inputManager.canSendKeyChord(keys) else { return }
        if !inputManager.isPasteInProgress && pendingShortcutTask == nil {
            inputManager.sendRemoteKeyChord(keys)
            return
        }
        let previous = pendingShortcutTask
        let taskID = UUID()
        pendingShortcutTaskID = taskID
        pendingShortcutTask = Task { @MainActor [weak self] in
            await previous?.value
            defer {
                if let self, self.pendingShortcutTaskID == taskID {
                    self.pendingShortcutTask = nil
                    self.pendingShortcutTaskID = nil
                }
            }
            guard let self, !Task.isCancelled else { return }
            while !Task.isCancelled, inputManager.isPasteInProgress {
                try? await Task.sleep(for: .milliseconds(10))
            }
            guard !Task.isCancelled,
                  self.canReceiveKeyboard,
                  self.softwareKeyboard.isFirstResponder,
                  self.inputManager === inputManager,
                  !inputManager.isTypingPassword,
                  inputManager.canSendKeyChord(keys) else { return }
            inputManager.sendRemoteKeyChord(keys)
        }
    }

    fileprivate func hideSoftwareKeyboard() {
        if showsKeyboard { onHideKeyboard?() }
    }

    private func isOverVideo(_ point: CGPoint) -> Bool {
        currentVideoRect.contains(point)
    }

    private func allowsDirectTouch(at point: CGPoint) -> Bool {
        let rect = currentVideoRect
        guard rect.width > 0, rect.height > 0 else { return false }
        return pointerModel.mode == .trackpad || rect.contains(point)
    }

    private func cursorPointForTouch(_ rawPoint: CGPoint) -> CGPoint {
        let rect = currentVideoRect
        if pointerModel.mode == .trackpad {
            return pointerModel.ensureVirtualPosition(in: rect.intersection(bounds))
        }
        pointerModel.syncIndirectPointer(at: rawPoint, in: rect)
        return pointerModel.virtualPosition ?? rawPoint
    }

    private func moveMouse(to point: CGPoint, from previous: CGPoint?, precomputedDelta: CGSize? = nil) {
        guard let inputManager else { return }
        let delta: CGSize
        if let precomputedDelta {
            relativeMoveRemainder = .zero
            delta = precomputedDelta
        } else {
            var rawDelta = previous.map { CGSize(width: point.x - $0.x, height: point.y - $0.y) } ?? .zero
            if inputManager.transportMode == .glkvmWebSocket, !inputManager.isGLKVMAbsoluteMouseMode {
                // HID rounds to integer deltas; retain sub-point motion from slow pointer moves.
                let x = rawDelta.width + relativeMoveRemainder.width
                let y = rawDelta.height + relativeMoveRemainder.height
                rawDelta = CGSize(width: x.rounded(.towardZero), height: y.rounded(.towardZero))
                relativeMoveRemainder = CGSize(width: x - rawDelta.width, height: y - rawDelta.height)
            } else {
                relativeMoveRemainder = .zero
            }
            delta = rawDelta
        }
        inputManager.handleVideoMouseMove(pointInView: viewport.unscaled(point, in: bounds.size),
                                          deltaInView: delta, viewSize: bounds.size, videoSize: videoSize)
    }

    private func moveTouchPointer(rawDelta: CGSize, to rawPoint: CGPoint, speed: CGFloat) -> CGPoint {
        let rect = currentVideoRect
        if pointerModel.mode == .trackpad {
            let scaled = CGSize(width: rawDelta.width * trackpadSpeed, height: rawDelta.height * trackpadSpeed)
            let result = pointerModel.moveRelative(delta: scaled, speedPointsPerSec: speed, in: rect.intersection(bounds))
            moveMouse(to: result.position, from: nil, precomputedDelta: result.delta)
            return result.position
        } else {
            let previous = pointerModel.virtualPosition ?? CGPoint(x: rawPoint.x - rawDelta.width, y: rawPoint.y - rawDelta.height)
            pointerModel.syncIndirectPointer(at: rawPoint, in: rect)
            let target = pointerModel.virtualPosition ?? rawPoint
            moveMouse(to: target, from: previous)
            return target
        }
    }

    private func sendButton(_ button: MouseButton, isDown: Bool, at point: CGPoint) {
        inputManager?.handleVideoMouseButton(button: button, isDown: isDown, pointInView: viewport.unscaled(point, in: bounds.size),
                                             viewSize: bounds.size, videoSize: videoSize)
    }

    private func sendTap(_ button: MouseButton, at point: CGPoint) {
        guard let inputManager else { return }
        inputManager.sendVideoMouseTap(button: button, pointInView: viewport.unscaled(point, in: bounds.size),
                                       viewSize: bounds.size, videoSize: videoSize, dwellNs: inputManager.tapPulseDurationNs)
    }

    private func cancelDoubleTapHoldTimer() {
        doubleTapHoldTask?.cancel()
        doubleTapHoldTask = nil
    }

    private func scheduleDoubleTapHoldTimer(startTime: TimeInterval) {
        cancelDoubleTapHoldTimer()
        let delay = spatialClickState.configuration.doubleTapDragHoldDelay
        guard delay > 0 else { return }
        doubleTapHoldTask = Task { @MainActor [weak self] in
            if self?.currentTimeForTesting == nil {
                let targetTime = startTime + delay
                while !Task.isCancelled {
                    guard let self else { return }
                    let remaining = targetTime - CACurrentMediaTime()
                    if remaining <= 0 { break }
                    let ns = UInt64((remaining * 1_000_000_000).rounded(.up))
                    try? await Task.sleep(nanoseconds: max(1_000_000, ns))
                }
            } else {
                let ns = UInt64((delay * 1_000_000_000).rounded(.up))
                try? await Task.sleep(nanoseconds: max(1_000_000, ns))
            }
            guard !Task.isCancelled, let self else { return }
            self.doubleTapHoldTask = nil
            guard self.canReceiveMouse,
                  self.pointerButtons.isEmpty,
                  self.longPressDragButton == nil,
                  self.primarySpatialTouch != nil else {
                return
            }
            let triggerTime = self.currentTimeForTesting == nil ? self.currentTime : max(self.currentTime, startTime + delay)
            if case .beginDrag(let anchorTarget) = self.spatialClickState.holdTimerExpired(at: triggerTime) {
                self.beginSpatialDoubleTapDrag(at: anchorTarget, currentPoint: self.lastPrimarySpatialPoint)
            }
        }
    }

    private func cancelPrimarySpatialInteraction(clearingPinchAnchor: Bool = true) {
        cancelDoubleTapHoldTimer()
        spatialClickState.cancelActiveFirstTap()
        primarySpatialTouch = nil
        if clearingPinchAnchor {
            pinchAnchor = nil
        }
    }

    private func beginSpatialDoubleTapDrag(at anchorTarget: CGPoint, currentPoint: CGPoint) {
        focusKeyboard()
        #if os(visionOS)
        consumeNextPinchRightClick()
        #endif
        doubleTapDragLastPoint = currentPoint
        doubleTapDragLastTime = currentTime
        let cursor = cursorPointForTouch(anchorTarget)
        triggerLightHaptic()
        sendButton(.left, isDown: true, at: cursor)
        showHoldRing(at: cursor, color: Self.leftDragRingColor)
    }

    private func endSpatialDoubleTapDrag(at rawPoint: CGPoint? = nil) {
        let releasePoint = pinchAnchor?.isDragging == false ? nil : rawPoint
        let cursor = releasePoint.map { cursorPointForTouch($0) } ?? pointerModel.virtualPosition ?? doubleTapDragLastPoint
        sendButton(.left, isDown: false, at: cursor)
        hideHoldRing()
    }

    private func emitPrimarySpatialTap(at rawTarget: CGPoint, modifiers: UIKeyModifierFlags? = nil) {
        guard canReceiveMouse, pointerButtons.isEmpty, !isTouchDragging, allowsDirectTouch(at: rawTarget) else { return }
        let cursor = cursorPointForTouch(rawTarget)
        #if os(visionOS)
        focusKeyboard(renew: true, modifiers: modifiers)
        if nextPinchRightClick {
            consumeNextPinchRightClick()
            triggerLightHaptic()
            showTapPulse(at: cursor, color: .systemOrange)
            sendTap(.right, at: cursor)
            return
        }
        #else
        focusKeyboard()
        #endif
        sendTap(.left, at: cursor)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard canReceiveMouse else { return false }
        // Hover may enter through a letterbox margin; keep tracking until it reaches the video.
        if gestureRecognizer === hover { return true }
        if gestureRecognizer === trackpadScroll || gestureRecognizer === wheelScroll {
            return !isTouchDragging && isOverVideo(gestureRecognizer.location(in: self))
        }
        if !pointerButtons.isEmpty || isTouchDragging { return false }
        if gestureRecognizer === touchMove || gestureRecognizer === touchDrag {
            if spatialClickState.isArmedSecondTap ||
                spatialClickState.isDoubleTapDragging ||
                spatialClickState.isSuppressingBounce {
                return false
            }
        }
        if gestureRecognizer === zoom { return true }
        if gestureRecognizer === touchDrag,
           touchMove.state == .began || touchMove.state == .changed {
            return false
        }
        #if os(visionOS)
        if gestureRecognizer === rightDrag,
           touchScroll.state == .began || touchScroll.state == .changed {
            return false
        }
        #endif
        let point = gestureRecognizer === touchScroll ? touchScrollOrigin(touchScroll) : gestureRecognizer.location(in: self)
        return allowsDirectTouch(at: point)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        gestureRecognizer === hover || other === hover
    }

    @objc private func handleHover(_ gesture: UIHoverGestureRecognizer) {
        let point = gesture.location(in: self)
        guard canReceiveMouse, pointerButtons.isEmpty, !isTouchDragging, !isPanningVideo,
              zoom.state != .began, zoom.state != .changed, isOverVideo(point),
              gesture.state == .began || gesture.state == .changed else {
            lastHoverPoint = nil
            return
        }
        stopCoasting()
        pointerModel.syncIndirectPointer(at: point, in: currentVideoRect)
        moveMouse(to: point, from: lastHoverPoint)
        lastHoverPoint = point
    }

    @objc private func handleTap(_ gesture: UIGestureRecognizer) {
        guard canReceiveMouse, pointerButtons.isEmpty, !isTouchDragging else { return }
        cancelPrimarySpatialInteraction()
        let rawPoint = gesture.location(in: self)
        guard allowsDirectTouch(at: rawPoint) else { return }
        #if os(visionOS)
        focusKeyboard(renew: true, modifiers: gesture.modifierFlags)
        #else
        focusKeyboard()
        #endif
        let cursor = cursorPointForTouch(rawPoint)
        let button: MouseButton = gesture === rightTap ? .right : .middle
        #if os(visionOS)
        consumeNextPinchRightClick()
        #endif
        triggerLightHaptic()
        showTapPulse(at: cursor, color: button == .right ? .systemOrange : .systemPurple)
        sendTap(button, at: cursor)
    }

    @objc func handleTouchMove(_ gesture: UIPanGestureRecognizer) {
        guard canReceiveMouse, pointerButtons.isEmpty, !isTouchDragging,
              gesture.state == .began || gesture.state == .changed else { return }
        if gesture.state == .began {
            cancelPrimarySpatialInteraction()
        }
        let point = gesture.location(in: self)
        let delta = gesture.translation(in: self)
        let velocity = gesture.velocity(in: self)
        let speed = hypot(velocity.x, velocity.y)
        _ = moveTouchPointer(rawDelta: CGSize(width: delta.x, height: delta.y), to: point, speed: speed)
        gesture.setTranslation(.zero, in: self)
    }

    @objc private func handleTouchDrag(_ gesture: UILongPressGestureRecognizer) {
        #if os(visionOS)
        if gesture.state == .began {
            guard canReceiveMouse, pointerButtons.isEmpty, !isTouchDragging else { return }
            cancelPrimarySpatialInteraction(clearingPinchAnchor: false)
            consumeNextPinchRightClick()
            focusKeyboard()
            let point = gesture.location(in: self)
            let cursor = cursorPointForTouch(pinchAnchor?.target ?? point)
            // Ignore drift while closing the pinch. Only motion after the ring starts a drag.
            pinchAnchor = PinchAnchor(origin: point, cursor: cursor)
            lastLongPressPoint = point
            lastLongPressTime = currentTime
            showHoldRing(at: cursor, color: Self.leftDragRingColor)
            pendingMenu = Task { [weak self, menuDelayAfterRing] in
                do { try await Task.sleep(for: menuDelayAfterRing) } catch { return }
                guard let self else { return }
                pendingMenu = nil
                hideHoldRing()
                guard canReceiveMouse, pointerButtons.isEmpty, inputManager?.isTypingPassword == false,
                      touchDrag.state == .began || touchDrag.state == .changed else { return }
                actionMenu.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: cursor))
            }
            return
        }
        if let pendingMenu {
            let moving = gesture.state == .changed
            if moving, pinchAnchor?.allowsDrag(to: gesture.location(in: self)) != true { return }
            pendingMenu.cancel()
            self.pendingMenu = nil
            guard moving, canReceiveMouse, let cursor = pointerModel.virtualPosition else {
                hideHoldRing()
                pinchAnchor = nil
                return
            }
            longPressDragButton = .left
            sendButton(.left, isDown: true, at: cursor)
        }
        #endif
        handleLongPressDrag(gesture, button: .left, ringColor: Self.leftDragRingColor)
    }

    #if os(visionOS)
    @objc private func handleRightDrag(_ gesture: UILongPressGestureRecognizer) {
        handleLongPressDrag(gesture, button: holdButton, ringColor: holdButton == .middle ? .systemPurple : .systemRed)
    }
    #else
    @objc private func handleMiddleDrag(_ gesture: UILongPressGestureRecognizer) {
        handleLongPressDrag(gesture, button: .middle, ringColor: .systemPurple)
    }
    #endif

    private func handleLongPressDrag(_ gesture: UIGestureRecognizer, button: MouseButton, ringColor: UIColor) {
        switch gesture.state {
        case .began:
            guard canReceiveMouse, pointerButtons.isEmpty, !isTouchDragging else { return }
            cancelPrimarySpatialInteraction(clearingPinchAnchor: button != .left)
            #if os(visionOS)
            consumeNextPinchRightClick()
            #endif
            focusKeyboard()
            longPressDragButton = button
            pointerModel.resetDragGesture()
            let rawPoint = gesture.location(in: self)
            lastLongPressPoint = rawPoint
            lastLongPressTime = currentTime
            let target = button == .left ? pinchAnchor?.target : nil
            let cursor = cursorPointForTouch(target ?? rawPoint)
            if button == .left { triggerMediumHaptic() } else { triggerLightHaptic() }
            sendButton(button, isDown: true, at: cursor)
            showHoldRing(at: cursor, color: ringColor)
        case .changed:
            guard canReceiveMouse, longPressDragButton == button else { return }
            let rawPoint = gesture.location(in: self)
            if button == .left, pinchAnchor?.allowsDrag(to: rawPoint) == false { return }
            let now = currentTime
            let dt = max(now - lastLongPressTime, 1.0 / 240.0)
            let delta = CGSize(width: rawPoint.x - lastLongPressPoint.x, height: rawPoint.y - lastLongPressPoint.y)
            let speed = hypot(delta.width, delta.height) / dt
            let cursor = moveTouchPointer(rawDelta: delta, to: rawPoint, speed: speed)
            updateHoldRing(at: cursor)
            lastLongPressPoint = rawPoint
            lastLongPressTime = now
        case .ended, .cancelled, .failed:
            guard longPressDragButton == button else { return }
            longPressDragButton = nil
            let cursor = pointerModel.virtualPosition ?? cursorPointForTouch(lastLongPressPoint)
            sendButton(button, isDown: false, at: cursor)
            hideHoldRing()
            if button == .left { pinchAnchor = nil }
        default: break
        }
    }

    private func updateViewport(factor: CGFloat = 1, anchor: CGPoint = .zero, translation: CGPoint = .zero) {
        let previous = viewport
        viewport.update(factor: factor, anchor: anchor, translation: translation, in: bounds.size, video: videoSize)
        videoView?.transform = CGAffineTransform(a: viewport.scale, b: 0, c: 0, d: viewport.scale,
                                                 tx: viewport.offset.x, ty: viewport.offset.y)
        if let position = pointerModel.virtualPosition, previous != viewport {
            let point = previous.unscaled(position, in: bounds.size)
            pointerModel.syncIndirectPointer(at: viewport.projected(point, in: bounds.size), in: currentVideoRect)
        }
    }

    @objc private func handleZoom(_ gesture: UIPinchGestureRecognizer) {
        guard canReceiveMouse, !isTouchDragging, gesture.state == .began || gesture.state == .changed else { return }
        if gesture.state == .began {
            cancelPrimarySpatialInteraction()
        }
        stopCoasting()
        let center = gesture.location(in: self)
        if gesture.state == .began { lastZoomCenter = center }
        let delta = CGPoint(x: center.x - lastZoomCenter.x, y: center.y - lastZoomCenter.y)
        updateViewport(factor: gesture.scale, anchor: lastZoomCenter, translation: delta)
        gesture.scale = 1
        lastZoomCenter = center
    }

    private func touchScrollOrigin(_ gesture: UIPanGestureRecognizer) -> CGPoint {
        let point = gesture.location(in: self)
        let translation = gesture.translation(in: self)
        return CGPoint(x: point.x - translation.x, y: point.y - translation.y)
    }

    @objc private func handleScroll(_ gesture: UIPanGestureRecognizer) {
        let state = gesture.state
        let spatial = gesture === touchScroll || gesture === touchMove
        if state == .began {
            if gesture === touchScroll {
                cancelPrimarySpatialInteraction()
            }
            stopCoasting()
            wheel = GestureWheel()
            lastScrollTranslation = .zero
            isPanningVideo = viewport.scale > 1 && panWhenZoomed && pointerButtons.isEmpty &&
                (gesture === touchScroll || gesture === trackpadScroll)
            if spatial && pointerModel.mode == .direct {
                touchScrollAnchor = touchScrollOrigin(gesture)
            } else {
                touchScrollAnchor = nil
            }
        }
        defer {
            if state == .ended || state == .cancelled || state == .failed {
                isPanningVideo = false
                touchScrollAnchor = nil
            }
        }
        guard canReceiveMouse, !isTouchDragging,
              state == .began || state == .changed || state == .ended else { return }
        // Resetting the recognizer's translation would also clear its release velocity.
        let translation = gesture.translation(in: self)
        let delta = CGPoint(x: translation.x - lastScrollTranslation.x, y: translation.y - lastScrollTranslation.y)
        lastScrollTranslation = translation
        if isPanningVideo {
            updateViewport(translation: delta)
            return
        }
        if gesture === wheelScroll {
            // A nonzero discrete update is already a wheel pulse; never round it to zero.
            func discreteSteps(_ value: CGFloat) -> CGFloat {
                value == 0 ? 0 : (value < 0 ? -1 : 1) * max(1, abs(value).rounded())
            }
            sendScroll(CGPoint(x: discreteSteps(-delta.x / 12), y: discreteSteps(delta.y / 12)))
            return
        }
        // The system already applies its scrolling direction to hardware events.
        let sign: CGFloat = spatial && inputManager?.usesNaturalScrolling == false ? -1 : 1
        let steps = wheel.steps(for: CGPoint(x: -delta.x * sign, y: delta.y * sign), speed: scrollSpeed)
        sendScroll(steps)
        if state == .ended, inputManager?.usesMomentumScrolling == true, touchScrollAnchor == nil {
            let velocity = gesture.velocity(in: self)
            wheel.fling(velocity: CGPoint(x: -velocity.x * sign, y: velocity.y * sign))
            startCoasting()
        }
    }

    private func sendScroll(_ steps: CGPoint) {
        guard steps != .zero else { return }
        let anchor = touchScrollAnchor.map { viewport.unscaled($0, in: bounds.size) }
        inputManager?.handleVideoMouseScroll(deltaX: steps.x, deltaY: steps.y, at: anchor,
                                             viewSize: bounds.size, videoSize: videoSize)
        touchScrollAnchor = nil
    }

    private func stopCoasting() {
        coasting?.cancel()
        coasting = nil
    }

    private func startCoasting() {
        coasting = Task { [weak self] in
            var last = CACurrentMediaTime()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                let now = CACurrentMediaTime()
                guard let self, !Task.isCancelled, self.canReceiveMouse, !self.isTouchDragging,
                      self.pointerButtons.isEmpty, self.inputManager?.isTypingPassword == false,
                      self.inputManager?.usesMomentumScrolling == true,
                      let steps = self.wheel.coast(seconds: now - last, speed: self.scrollSpeed) else { return }
                self.sendScroll(steps)
                last = now
            }
        }
    }

    private func isSpatialTouch(_ touch: UITouch) -> Bool {
        #if os(visionOS)
        touch.type == .direct || touch.type == .indirect
        #else
        touch.type == .direct
        #endif
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        stopCoasting()
        let spatialTouches = touches.filter(isSpatialTouch)
        if !spatialTouches.isEmpty {
            let activeSpatialCount = (event?.allTouches ?? touches).filter {
                isSpatialTouch($0) && $0.phase != .ended && $0.phase != .cancelled
            }.count
            if activeSpatialCount > 1 {
                cancelDoubleTapHoldTimer()
                if spatialClickState.isDoubleTapDragging {
                    let pt = primarySpatialTouch?.location(in: self) ?? lastPrimarySpatialPoint
                    if case .endDrag(let endPoint) = spatialClickState.touchCancelled(at: pt) {
                        endSpatialDoubleTapDrag(at: pointerModel.mode == .direct ? endPoint : nil)
                    }
                } else {
                    spatialClickState.cancelActiveFirstTap()
                }
                primarySpatialTouch = nil
                pinchAnchor = nil
            } else if activeSpatialCount == 1, canReceiveMouse, pointerButtons.isEmpty, !isTouchDragging,
                      let touch = spatialTouches.first {
                cancelDoubleTapHoldTimer()
                let point = touch.location(in: self)
                if allowsDirectTouch(at: point) {
                    let touchKind: SpatialTouchKind = touch.type == .indirect ? .indirect : .direct
                    if touchKind != lastSpatialTouchKind {
                        lastSpatialTouchKind = touchKind
                        spatialClickState.configuration = SpatialClickStateMachine.Configuration(touchKind: touchKind)
                    }
                    let now = currentTime
                    #if os(visionOS)
                    spatialClickState.configuration.firstTapMaxDuration = touchDrag.minimumPressDuration
                    let anchor = PinchAnchor(origin: point, cursor: pointerModel.virtualPosition)
                    pinchAnchor = anchor
                    let anchorTarget: CGPoint? = anchor.target
                    let allowDoubleTap = !nextPinchRightClick
                    #else
                    let anchorTarget: CGPoint? = nil
                    let allowDoubleTap = true
                    #endif
                    primarySpatialTouch = touch
                    lastPrimarySpatialPoint = point
                    _ = spatialClickState.touchBegan(
                        at: point,
                        time: now,
                        anchorTarget: anchorTarget,
                        allowDoubleTap: allowDoubleTap
                    )
                    if spatialClickState.isArmedSecondTap {
                        scheduleDoubleTapHoldTimer(startTime: now)
                    }
                } else {
                    cancelPrimarySpatialInteraction()
                }
            }
        }

        let pointers = touches.filter { $0.type == .indirectPointer }
        guard canReceiveMouse, !isTouchDragging, let touch = pointers.first else { return }
        let point = touch.location(in: self)
        let isStarting = pointerTouches.isEmpty && pointerButtons.isEmpty
        if isStarting {
            guard isOverVideo(point) else { return }
            focusKeyboard(renew: touch.tapCount <= 1, modifiers: event?.modifierFlags)
            lastHoverPoint = nil
        }
        if isOverVideo(point) {
            pointerModel.syncIndirectPointer(at: point, in: currentVideoRect)
        }
        pointerTouches.formUnion(pointers)
        if let mask = event?.buttonMask, !mask.isEmpty {
            reconcilePointerButtons(mask, at: point)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        if let touch = primarySpatialTouch, touches.contains(touch) {
            let point = touch.location(in: self)
            lastPrimarySpatialPoint = point
            if spatialClickState.isDoubleTapDragging {
                if canReceiveMouse, pinchAnchor?.allowsDrag(to: point) != false {
                    let now = currentTime
                    let dt = max(now - doubleTapDragLastTime, 1.0 / 240.0)
                    let delta = CGSize(width: point.x - doubleTapDragLastPoint.x, height: point.y - doubleTapDragLastPoint.y)
                    let speed = hypot(delta.width, delta.height) / dt
                    let cursor = moveTouchPointer(rawDelta: delta, to: point, speed: speed)
                    updateHoldRing(at: cursor)
                    doubleTapDragLastPoint = point
                    doubleTapDragLastTime = now
                }
            } else if canReceiveMouse, pointerButtons.isEmpty, longPressDragButton == nil {
                let action = spatialClickState.touchMoved(to: point, time: currentTime)
                switch action {
                case .beginDrag(let anchorTarget):
                    cancelDoubleTapHoldTimer()
                    beginSpatialDoubleTapDrag(at: anchorTarget, currentPoint: point)
                case .beginMove, .none, .emitTap, .endDrag:
                    break
                }
            }
        }
        guard canReceiveMouse, let touch = activePointer(in: touches) else { return }
        let point = touch.location(in: self)
        if isOverVideo(point) {
            pointerModel.syncIndirectPointer(at: point, in: currentVideoRect)
        }
        if let mask = event?.buttonMask, !mask.isEmpty { reconcilePointerButtons(mask, at: point) }
        if !pointerButtons.isEmpty { moveMouse(to: point, from: touch.previousLocation(in: self)) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        if let touch = primarySpatialTouch, touches.contains(touch) {
            cancelDoubleTapHoldTimer()
            let point = touch.location(in: self)
            #if os(visionOS)
            let recordDoubleTap = !nextPinchRightClick
            #else
            let recordDoubleTap = true
            #endif
            let action = spatialClickState.touchEnded(
                at: point,
                time: currentTime,
                tapTarget: pinchAnchor?.target,
                recordDoubleTapCandidate: recordDoubleTap
            )
            primarySpatialTouch = nil
            switch action {
            case .emitTap(let target):
                emitPrimarySpatialTap(at: target, modifiers: event?.modifierFlags)
            case .endDrag(let endPoint):
                endSpatialDoubleTapDrag(at: pointerModel.mode == .direct ? endPoint : nil)
            case .none, .beginMove, .beginDrag:
                break
            }
            pinchAnchor = nil
        }

        guard let touch = activePointer(in: touches) else { return }
        pointerTouches.subtract(touches)
        let point = touch.location(in: self)
        if isOverVideo(point) {
            pointerModel.syncIndirectPointer(at: point, in: currentVideoRect)
        }
        // visionOS can still include the released button in the final event's mask.
        if pointerTouches.isEmpty {
            reconcilePointerButtons([], at: point)
        } else if let mask = event?.buttonMask {
            reconcilePointerButtons(mask, at: point)
        }
        if pointerButtons.isEmpty { lastHoverPoint = nil }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        if let touch = primarySpatialTouch, touches.contains(touch) {
            cancelDoubleTapHoldTimer()
            let point = touch.location(in: self)
            let action = spatialClickState.touchCancelled(at: point)
            primarySpatialTouch = nil
            if case .endDrag(let endPoint) = action {
                endSpatialDoubleTapDrag(at: pointerModel.mode == .direct ? endPoint : nil)
            }
            pinchAnchor = nil
        }
        guard let touch = activePointer(in: touches) else { return }
        reconcilePointerButtons([], at: touch.location(in: self))
        pointerTouches.removeAll()
        lastHoverPoint = nil
    }

    private func activePointer(in touches: Set<UITouch>) -> UITouch? {
        if let touch = touches.first(where: { pointerTouches.contains($0) }) { return touch }
        guard !pointerButtons.isEmpty else { return nil }
        return touches.first { $0.type == .indirectPointer }
    }

    private func reconcilePointerButtons(_ mask: UIEvent.ButtonMask, at point: CGPoint) {
        var buttons: [MouseButton] = []
        if mask.contains(.primary) { buttons.append(.left) }
        if mask.contains(.secondary), !middleSecondary { buttons.append(.right) }
        if mask.contains(.button(3)) || (middleSecondary && mask.contains(.secondary)) { buttons.append(.middle) }
        for button in pointerButtons where !buttons.contains(button) { sendButton(button, isDown: false, at: point) }
        for button in buttons where !pointerButtons.contains(button) {
            #if os(visionOS)
            consumeNextPinchRightClick()
            #endif
            sendButton(button, isDown: true, at: point)
        }
        pointerButtons = buttons
    }
}

#if os(visionOS)
extension PadInputContainerView: @MainActor UIEditMenuInteractionDelegate {
    func editMenuInteraction(_ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration,
                             suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard canReceiveMouse, let inputManager else { return nil }
        let copy = UIAction(title: "Copy Screen Text…", image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
            guard let self, canReceiveMouse else { return }
            self.inputManager?.performRemoteKeyboardAction(.copyScreenText)
        }
        let paste = UIAction(title: "Paste", image: UIImage(systemName: "doc.on.clipboard"), identifier: .paste,
                             attributes: inputManager.canTypeMacClipboard ? [] : .disabled) { [weak self] _ in
            guard let self, canReceiveMouse else { return }
            self.inputManager?.performRemoteKeyboardAction(.paste)
        }
        let point = configuration.sourcePoint
        let rightClick = UIAction(title: "Right-Click", image: UIImage(systemName: "contextualmenu.and.cursorarrow")) { [weak self] _ in
            guard let self, canReceiveMouse, pointerButtons.isEmpty, !isTouchDragging else { return }
            sendTap(.right, at: point)
        }
        return UIMenu(children: [copy, paste, rightClick])
    }
}

extension PadInputContainerView: UIPointerInteractionDelegate {
    func pointerInteraction(_ interaction: UIPointerInteraction, regionFor request: UIPointerRegionRequest,
                            defaultRegion: UIPointerRegion) -> UIPointerRegion? {
        let rect = currentVideoRect
        guard canReceiveMouse, rect.contains(request.location) else { return nil }
        return UIPointerRegion(rect: rect, identifier: nil)
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        .hidden()
    }
}
#endif

private final class PadSoftwareKeyboardResponder: PadKeyboardResponder, UIKeyInput {
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var autocorrectionType: UITextAutocorrectionType = .no
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var inlinePredictionType: UITextInlinePredictionType = .no
    var mathExpressionCompletionType: UITextMathExpressionCompletionType = .no
    #if os(iOS)
    var writingToolsBehavior: UIWritingToolsBehavior = .none
    #endif

    #if os(visionOS)
    var externalPendingModifiers: (() -> UIKeyModifierFlags)?
    var onClearExternalModifiers: (() -> Void)?
    var deferExternalModifierClear = false
    private var pendingExternalModifierClear = false

    func resetPendingExternalModifierClear() {
        pendingExternalModifierClear = false
    }
    #endif

    private var pendingModifiers: UIKeyModifierFlags = [] {
        didSet {
            #if os(iOS)
            for (modifier, button) in modifierButtons {
                button.isSelected = pendingModifiers.contains(modifier)
                if button.isSelected {
                    button.accessibilityTraits.insert(.selected)
                } else {
                    button.accessibilityTraits.remove(.selected)
                }
            }
            #endif
        }
    }
    #if os(iOS)
    private var modifierButtons: [(UIKeyModifierFlags, UIButton)] = []
    #endif

    // The guest owns the text buffer; keep Backspace available regardless of its contents.
    var hasText: Bool { true }

    func insertText(_ text: String) {
        guard !text.isEmpty else { return }
        inputOwner?.handleSoftwareText(text, modifiers: takePendingModifiers())
    }

    func deleteBackward() { sendSpecialKey(.keyboardDeleteOrBackspace) }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let didResign = super.resignFirstResponder()
        if didResign {
            #if os(visionOS)
            clearPendingModifiers(deferExternalCallback: deferExternalModifierClear)
            #else
            clearPendingModifiers()
            #endif
        }
        return didResign
    }

    func clearPendingModifiers(deferExternalCallback: Bool = false) {
        pendingModifiers = []
        #if os(visionOS)
        guard let callback = onClearExternalModifiers else { return }
        if deferExternalCallback {
            guard externalPendingModifiers?().isEmpty == false else { return }
            guard !pendingExternalModifierClear else { return }
            pendingExternalModifierClear = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingExternalModifierClear else { return }
                self.pendingExternalModifierClear = false
                callback()
            }
        } else {
            pendingExternalModifierClear = false
            callback()
        }
        #endif
    }

    fileprivate func takePendingModifiers() -> UIKeyModifierFlags {
        #if os(visionOS)
        guard !pendingExternalModifierClear else {
            pendingModifiers = []
            return []
        }
        let external = externalPendingModifiers?() ?? []
        let modifiers = external.isEmpty ? pendingModifiers : external
        if !external.isEmpty {
            clearPendingModifiers(deferExternalCallback: deferExternalModifierClear)
        } else {
            pendingModifiers = []
        }
        return modifiers
        #else
        let modifiers = pendingModifiers
        clearPendingModifiers()
        return modifiers
        #endif
    }

    private func sendSpecialKey(_ key: UIKeyboardHIDUsage) {
        inputOwner?.sendSpecialKey(key, modifiers: takePendingModifiers())
    }

    #if os(iOS)
    override var inputAccessoryView: UIView? { accessory }

    private lazy var accessory: UIView = {
        let view = UIInputView(frame: CGRect(x: 0, y: 0, width: 0, height: 48), inputViewStyle: .keyboard)
        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        let keys = UIStackView()
        keys.spacing = 4
        keys.alignment = .center
        keys.isLayoutMarginsRelativeArrangement = true
        keys.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)
        view.addSubview(scroll)
        scroll.addSubview(keys)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        keys.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            keys.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            keys.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            keys.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            keys.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            keys.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])

        @MainActor @discardableResult
        func addButton(_ title: String, accessibilityLabel: String? = nil, action: @escaping @MainActor () -> Void) -> UIButton {
            var configuration = UIButton.Configuration.bordered()
            configuration.title = title
            let button = UIButton(configuration: configuration, primaryAction: UIAction { _ in action() })
            button.accessibilityLabel = accessibilityLabel ?? title
            keys.addArrangedSubview(button)
            return button
        }

        @MainActor @discardableResult
        func addMenuButton(
            _ title: String,
            accessibilityLabel: String? = nil,
            elementProvider: @escaping @MainActor () -> [UIMenuElement]
        ) -> UIButton {
            var configuration = UIButton.Configuration.bordered()
            configuration.title = title
            configuration.indicator = .popup
            let button = UIButton(configuration: configuration)
            button.accessibilityLabel = accessibilityLabel ?? title
            button.showsMenuAsPrimaryAction = true
            button.menu = UIMenu(children: [
                UIDeferredMenuElement.uncached { completion in
                    MainActor.assumeIsolated {
                        completion(elementProvider())
                    }
                }
            ])
            keys.addArrangedSubview(button)
            return button
        }

        addButton("Hide", accessibilityLabel: "Hide Remote Keyboard") { [weak self] in
            self?.clearPendingModifiers()
            self?.inputOwner?.hideSoftwareKeyboard()
        }
        let modifiers: [(String, String, UIKeyModifierFlags)] = [
            ("Ctrl", "Control", .control), ("Alt", "Alt", .alternate),
            ("Cmd", "Command", .command), ("Shift", "Shift", .shift),
        ]
        for (title, label, modifier) in modifiers {
            let button = addButton(title, accessibilityLabel: label) { [weak self] in
                self?.pendingModifiers.formSymmetricDifference(modifier)
            }
            button.configurationUpdateHandler = { button in
                var configuration: UIButton.Configuration = button.isSelected ? .borderedProminent() : .bordered()
                configuration.title = title
                button.configuration = configuration
            }
            modifierButtons.append((modifier, button))
        }
        let coreKeys: [(String, String?, UIKeyboardHIDUsage)] = [
            ("Esc", "Escape", .keyboardEscape),
            ("Tab", nil, .keyboardTab),
            ("←", "Left Arrow", .keyboardLeftArrow),
            ("↑", "Up Arrow", .keyboardUpArrow),
            ("↓", "Down Arrow", .keyboardDownArrow),
            ("→", "Right Arrow", .keyboardRightArrow),
        ]
        for (title, label, key) in coreKeys {
            addButton(title, accessibilityLabel: label) { [weak self] in self?.sendSpecialKey(key) }
        }
        addButton("Ctrl+Alt+Del", accessibilityLabel: "Control Alt Delete") { [weak self] in
            self?.clearPendingModifiers()
            self?.inputOwner?.sendSpecialKey(.keyboardDeleteForward, modifiers: [.control, .alternate])
        }

        let extraKeys: [(title: String, usage: UIKeyboardHIDUsage, hidKeys: [String])] = [
            ("Forward Delete", .keyboardDeleteForward, ["Delete"]),
            ("Insert", .keyboardInsert, ["Insert"]),
            ("Print Screen", .keyboardPrintScreen, ["PrintScreen"]),
            ("Home", .keyboardHome, ["Home"]),
            ("End", .keyboardEnd, ["End"]),
            ("Page Up", .keyboardPageUp, ["PageUp"]),
            ("Page Down", .keyboardPageDown, ["PageDown"]),
            ("Scroll Lock", .keyboardScrollLock, ["ScrollLock"]),
            ("Pause / Break", .keyboardPause, ["Pause"]),
            ("Context Menu", .keyboardApplication, ["ContextMenu"]),
        ]
        addMenuButton("Keys", accessibilityLabel: "Keys") { [weak self] in
            extraKeys.map { item in
                let enabled = self?.inputOwner?.canSendKeyChord(item.hidKeys) ?? false
                return UIAction(title: item.title, attributes: enabled ? [] : .disabled) { [weak self] _ in
                    self?.sendSpecialKey(item.usage)
                }
            }
        }

        let functionKeys: [(title: String, usage: UIKeyboardHIDUsage, hidKeys: [String])] = [
            ("F1", .keyboardF1, ["F1"]), ("F2", .keyboardF2, ["F2"]),
            ("F3", .keyboardF3, ["F3"]), ("F4", .keyboardF4, ["F4"]),
            ("F5", .keyboardF5, ["F5"]), ("F6", .keyboardF6, ["F6"]),
            ("F7", .keyboardF7, ["F7"]), ("F8", .keyboardF8, ["F8"]),
            ("F9", .keyboardF9, ["F9"]), ("F10", .keyboardF10, ["F10"]),
            ("F11", .keyboardF11, ["F11"]), ("F12", .keyboardF12, ["F12"]),
        ]
        addMenuButton("F1–F12", accessibilityLabel: "Function Keys") { [weak self] in
            functionKeys.map { item in
                let enabled = self?.inputOwner?.canSendKeyChord(item.hidKeys) ?? false
                return UIAction(title: item.title, attributes: enabled ? [] : .disabled) { [weak self] _ in
                    self?.sendSpecialKey(item.usage)
                }
            }
        }

        addMenuButton("Shortcuts", accessibilityLabel: "Shortcuts") { [weak self] in
            let makeAction: (RemoteShortcutPreset) -> UIAction = { preset in
                let enabled = self?.inputOwner?.canSendKeyChord(preset.keys) ?? false
                return UIAction(title: preset.title, attributes: enabled ? [] : .disabled) { [weak self] _ in
                    self?.clearPendingModifiers()
                    self?.inputOwner?.sendRemoteShortcutChord(preset.keys)
                }
            }
            var elements: [UIMenuElement] = ViewerShortcutBarLayout.mobileShortcutsMenuPresets.map(makeAction)
            let devicePresets = self?.inputOwner?.liveDeviceShortcutPresets() ?? []
            if !devicePresets.isEmpty {
                elements.append(UIMenu(options: .displayInline, children: devicePresets.map(makeAction)))
            }
            return elements
        }
        return view
    }()
    #endif
}

@MainActor
final class PadInputTestSession {
    enum RecordedEvent: Equatable {
        case mouseButton(button: String, isDown: Bool, x: Double, y: Double)
        case mouseMove(x: Double, y: Double)
        case keyboard(hidKey: String?, keyCode: Int, isDown: Bool, modifiers: Int)
    }

    private final class Transport: InputTransport {
        var isConnected = true
        var isConnecting = false
        var isStreamStalled = false
        var events: [InputEvent] = []

        func sendInputEvent(_ event: InputEvent) {
            events.append(event)
        }
    }

    private let transport = Transport()
    let inputManager = InputManager()
    let videoView = UIView(frame: CGRect(x: 0, y: 0, width: 1000, height: 800))
    let container = PadInputContainerView()
    var pendingModifiers: UIKeyModifierFlags = []
    var nextPinchRightClick = false

    init(
        size: CGSize = CGSize(width: 1000, height: 800),
        videoSize: CGSize = CGSize(width: 1000, height: 800),
        touchMode: PadTouchMode = .trackpad,
        isKeyboardCaptureEnabled: Bool = true,
        isMouseCaptureEnabled: Bool = true,
        tapPulseDurationNs: UInt64 = 0
    ) {
        inputManager.setup(with: transport)
        inputManager.transportMode = .webRTC
        inputManager.tapPulseDurationNs = tapPulseDurationNs
        inputManager.isKeyboardCaptureEnabled = isKeyboardCaptureEnabled
        inputManager.isMouseCaptureEnabled = isMouseCaptureEnabled

        container.frame = CGRect(origin: .zero, size: size)
        container.windowIsKeyForTesting = true
        configure(
            videoSize: videoSize,
            touchMode: touchMode,
            isInputEnabled: true,
            isKeyboardCaptureEnabled: isKeyboardCaptureEnabled
        )
        container.layoutIfNeeded()
    }

    func configure(
        videoSize: CGSize = CGSize(width: 1000, height: 800),
        touchMode: PadTouchMode = .trackpad,
        isInputEnabled: Bool = true,
        isKeyboardCaptureEnabled: Bool = true,
        showsKeyboard: Bool = false
    ) {
        inputManager.isKeyboardCaptureEnabled = isKeyboardCaptureEnabled
        container.configure(
            videoView: videoView,
            videoSize: videoSize,
            inputManager: inputManager,
            isInputEnabled: isInputEnabled,
            isKeyboardCaptureEnabled: isKeyboardCaptureEnabled,
            touchMode: touchMode,
            gestures: ViewerGesturePreferences(),
            showsKeyboard: showsKeyboard,
            onHideKeyboard: {},
            pendingModifiers: { [weak self] in self?.pendingModifiers ?? [] },
            onClearPendingModifiers: { [weak self] in self?.pendingModifiers = [] },
            nextPinchRightClick: nextPinchRightClick,
            onConsumeNextPinchRightClick: { [weak self] in self?.nextPinchRightClick = false }
        )
    }

    func clearEvents() {
        transport.events.removeAll()
    }

    var recordedEvents: [RecordedEvent] {
        transport.events.compactMap { event in
            switch event.type {
            case "mouse-button":
                guard case .int(let rawButton) = event.data["button"],
                      case .bool(let isDown) = event.data["isDown"],
                      case .double(let x) = event.data["x"],
                      case .double(let y) = event.data["y"] else { return nil }
                let name: String = switch rawButton {
                case 0: "left"
                case 1: "right"
                case 2: "middle"
                default: "unknown"
                }
                return .mouseButton(button: name, isDown: isDown, x: x, y: y)
            case "mouse-move":
                guard case .double(let x) = event.data["x"],
                      case .double(let y) = event.data["y"] else { return nil }
                return .mouseMove(x: x, y: y)
            case "keyboard":
                guard case .int(let code) = event.data["keyCode"],
                      case .bool(let isDown) = event.data["isKeyDown"],
                      case .int(let modifiers) = event.data["modifiers"] else { return nil }
                let hidKey = UInt16(exactly: code).flatMap { KeyboardHID.hidName(forKeyCode: $0) }
                return .keyboard(hidKey: hidKey, keyCode: code, isDown: isDown, modifiers: modifiers)
            default:
                return nil
            }
        }
    }

    var mouseButtonEvents: [RecordedEvent] {
        recordedEvents.filter {
            if case .mouseButton = $0 { return true }
            return false
        }
    }

    var keyboardEvents: [RecordedEvent] {
        recordedEvents.filter {
            if case .keyboard = $0 { return true }
            return false
        }
    }
}
#endif
