#if os(iOS)
import SwiftUI
import UIKit
import OverlookFoundation
import OverlookInput
import OverlookStreaming

struct PadInputView: UIViewRepresentable {
    let videoView: WebRTCManager.VideoRendererView
    let videoSize: CGSize?
    let inputManager: InputManager
    let isInputEnabled: Bool
    let isKeyboardCaptureEnabled: Bool
    @Binding var showsKeyboard: Bool

    func makeUIView(context: Context) -> PadInputContainerView {
        PadInputContainerView()
    }

    func updateUIView(_ view: PadInputContainerView, context: Context) {
        view.configure(
            videoView: videoView, videoSize: videoSize, inputManager: inputManager,
            isInputEnabled: isInputEnabled, isKeyboardCaptureEnabled: isKeyboardCaptureEnabled,
            showsKeyboard: showsKeyboard,
            onHideKeyboard: { showsKeyboard = false }
        )
    }

    static func dismantleUIView(_ view: PadInputContainerView, coordinator: ()) {
        view.disableInput()
    }
}

class PadKeyboardResponder: UIView {
    weak var inputOwner: PadInputContainerView?

    override var canBecomeFirstResponder: Bool { inputOwner?.canReceiveKeyboard == true }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let wasFirstResponder = isFirstResponder
        let didResign = super.resignFirstResponder()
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
    private weak var videoView: WebRTCManager.VideoRendererView?
    private var videoSize: CGSize?
    private var inputManager: InputManager?
    private var isInputEnabled = false
    private var isKeyboardCaptureEnabled = false
    private var showsKeyboard = false
    private var onHideKeyboard: (() -> Void)?
    private let softwareKeyboard = PadSoftwareKeyboardResponder(frame: .zero)

    private var heldKeys: [UIKey] = []
    private var pointerTouches: Set<UITouch> = []
    private var pointerButtons: [MouseButton] = []
    private var lastHoverPoint: CGPoint?
    private var relativeMoveRemainder = CGSize.zero
    private var scrollRemainder = CGSize.zero
    private var touchScrollAnchor: CGPoint?
    private var isTouchDragging = false
    private var lastDragPoint = CGPoint.zero

    private var canReceiveInput: Bool { isInputEnabled && window?.isKeyWindow == true }
    fileprivate var canReceiveKeyboard: Bool { canReceiveInput && isKeyboardCaptureEnabled }
    private var canReceiveMouse: Bool { canReceiveInput && inputManager?.isMouseCaptureEnabled == true }

    private lazy var hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover))
    private lazy var leftTap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
    private lazy var rightTap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
    private lazy var touchMove = UIPanGestureRecognizer(target: self, action: #selector(handleTouchMove))
    private lazy var touchDrag = UILongPressGestureRecognizer(target: self, action: #selector(handleTouchDrag))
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

        let directTouch = NSNumber(value: UITouch.TouchType.direct.rawValue)
        for gesture in [leftTap, rightTap, touchMove, touchDrag, touchScroll] as [UIGestureRecognizer] {
            gesture.allowedTouchTypes = [directTouch]
        }
        rightTap.numberOfTouchesRequired = 2
        leftTap.require(toFail: rightTap)
        touchMove.maximumNumberOfTouches = 1
        touchScroll.minimumNumberOfTouches = 2
        touchScroll.maximumNumberOfTouches = 2
        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        hover.cancelsTouchesInView = false
        // Scroll pans consume indirect scroll events, not pointer drags or finger pans.
        trackpadScroll.allowedTouchTypes = []
        trackpadScroll.allowedScrollTypesMask = .continuous
        wheelScroll.allowedTouchTypes = []
        wheelScroll.allowedScrollTypesMask = .discrete
        for gesture in [hover, leftTap, rightTap, touchMove, touchDrag, touchScroll, trackpadScroll, wheelScroll] as [UIGestureRecognizer] {
            gesture.delegate = self
            gesture.isEnabled = false
            addGestureRecognizer(gesture)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        videoView: WebRTCManager.VideoRendererView, videoSize: CGSize?, inputManager: InputManager,
        isInputEnabled: Bool, isKeyboardCaptureEnabled: Bool, showsKeyboard: Bool,
        onHideKeyboard: @escaping () -> Void
    ) {
        let videoChanged = self.videoView !== videoView
        let managerChanged = self.inputManager !== inputManager
        let shouldFocus = videoChanged || managerChanged || !self.isInputEnabled ||
            !self.isKeyboardCaptureEnabled || self.showsKeyboard != showsKeyboard
        if videoChanged || managerChanged { releaseInput() }
        if videoChanged {
            self.videoView?.removeFromSuperview()
            self.videoView = videoView
            videoView.isUserInteractionEnabled = false
            videoView.frame = bounds
            videoView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            insertSubview(videoView, at: 0)
        }
        self.videoSize = videoSize
        self.inputManager = inputManager
        self.onHideKeyboard = onHideKeyboard
        self.showsKeyboard = showsKeyboard
        self.isKeyboardCaptureEnabled = isKeyboardCaptureEnabled
        self.isInputEnabled = isInputEnabled
        updateInputAvailability(shouldFocus: shouldFocus)
    }

    func disableInput() {
        isInputEnabled = false
        updateInputAvailability(shouldFocus: false)
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if let window, window !== newWindow {
            NotificationCenter.default.removeObserver(self, name: UIWindow.didBecomeKeyNotification, object: window)
            NotificationCenter.default.removeObserver(self, name: UIWindow.didResignKeyNotification, object: window)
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
        }
        updateInputAvailability(shouldFocus: true)
    }

    @objc private func windowKeyStatusChanged(_ notification: Notification) {
        if notification.name == UIWindow.didResignKeyNotification { inputManager?.cancelPaste() }
        updateInputAvailability(shouldFocus: true)
    }

    private func updateInputAvailability(shouldFocus: Bool) {
        let enabled = canReceiveInput
        if !enabled { releaseInput() }
        isUserInteractionEnabled = enabled
        gestureRecognizers?.forEach { $0.isEnabled = enabled }
        if !canReceiveKeyboard {
            resignKeyboard()
        } else if shouldFocus {
            focusKeyboard()
        }
    }

    private func focusKeyboard() {
        guard canReceiveKeyboard else { return }
        let responder: PadKeyboardResponder = showsKeyboard ? softwareKeyboard : self
        if !responder.isFirstResponder { responder.becomeFirstResponder() }
    }

    private func resignKeyboard() {
        if softwareKeyboard.isFirstResponder { softwareKeyboard.resignFirstResponder() }
        if isFirstResponder { resignFirstResponder() }
    }

    private func releaseInput() {
        if !heldKeys.isEmpty || !pointerButtons.isEmpty || isTouchDragging {
            inputManager?.releaseHeldInput(preservingPaste: true)
        }
        heldKeys.removeAll()
        pointerButtons.removeAll()
        pointerTouches.removeAll()
        lastHoverPoint = nil
        relativeMoveRemainder = .zero
        scrollRemainder = .zero
        touchScrollAnchor = nil
        isTouchDragging = false
        softwareKeyboard.clearPendingModifiers()
    }

    fileprivate func releaseHardwareKeys() {
        for key in heldKeys.reversed() { inputManager?.handleHardwareKey(key, isDown: false) }
        heldKeys.removeAll()
    }

    fileprivate func handleHardwareKey(_ key: UIKey, isDown: Bool) -> Bool {
        guard canReceiveKeyboard, let inputManager else { return false }
        if isDown {
            if !heldKeys.contains(where: { $0.keyCode == key.keyCode }) { heldKeys.append(key) }
        } else {
            guard let index = heldKeys.firstIndex(where: { $0.keyCode == key.keyCode }) else { return true }
            heldKeys.remove(at: index)
        }
        inputManager.handleHardwareKey(key, isDown: isDown)
        return true
    }

    fileprivate func handleSoftwareText(_ text: String, modifiers: UIKeyModifierFlags) {
        guard canReceiveKeyboard, softwareKeyboard.isFirstResponder else { return }
        switch text {
        case "\n", "\r", "\r\n": sendSpecialKey(.keyboardReturnOrEnter, modifiers: modifiers)
        case "\t": sendSpecialKey(.keyboardTab, modifiers: modifiers)
        default: inputManager?.handleSoftwareText(text, modifiers: modifiers)
        }
    }

    fileprivate func sendSpecialKey(_ key: UIKeyboardHIDUsage, modifiers: UIKeyModifierFlags) {
        guard canReceiveKeyboard, softwareKeyboard.isFirstResponder else { return }
        inputManager?.sendSpecialKey(key, modifiers: modifiers)
    }

    fileprivate func hideSoftwareKeyboard() { onHideKeyboard?() }

    private func isOverVideo(_ point: CGPoint) -> Bool {
        InputManager.videoContentRect(viewSize: bounds.size, videoSize: videoSize).contains(point)
    }

    private func moveMouse(to point: CGPoint, from previous: CGPoint?) {
        guard let inputManager else { return }
        var delta = previous.map { CGSize(width: point.x - $0.x, height: point.y - $0.y) } ?? .zero
        if inputManager.transportMode == .glkvmWebSocket, !inputManager.isGLKVMAbsoluteMouseMode {
            // HID rounds to integer deltas; retain sub-point motion from slow pointer moves.
            let x = delta.width + relativeMoveRemainder.width
            let y = delta.height + relativeMoveRemainder.height
            delta = CGSize(width: x.rounded(.towardZero), height: y.rounded(.towardZero))
            relativeMoveRemainder = CGSize(width: x - delta.width, height: y - delta.height)
        } else {
            relativeMoveRemainder = .zero
        }
        inputManager.handleVideoMouseMove(pointInView: point, deltaInView: delta, viewSize: bounds.size, videoSize: videoSize)
    }

    private func sendButton(_ button: MouseButton, isDown: Bool, at point: CGPoint) {
        inputManager?.handleVideoMouseButton(button: button, isDown: isDown, pointInView: point,
                                             viewSize: bounds.size, videoSize: videoSize)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard canReceiveMouse else { return false }
        // Hover may enter through a letterbox margin; keep tracking until it reaches the video.
        if gestureRecognizer === hover { return true }
        let point = gestureRecognizer === touchScroll ? touchScrollOrigin() : gestureRecognizer.location(in: self)
        return (pointerButtons.isEmpty || gestureRecognizer === trackpadScroll || gestureRecognizer === wheelScroll) &&
            !isTouchDragging && isOverVideo(point)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        gestureRecognizer === hover || other === hover
    }

    @objc private func handleHover(_ gesture: UIHoverGestureRecognizer) {
        let point = gesture.location(in: self)
        guard canReceiveMouse, pointerButtons.isEmpty, !isTouchDragging, isOverVideo(point),
              gesture.state == .began || gesture.state == .changed else {
            lastHoverPoint = nil
            return
        }
        moveMouse(to: point, from: lastHoverPoint)
        lastHoverPoint = point
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        guard canReceiveMouse, pointerButtons.isEmpty, !isTouchDragging else { return }
        let point = gesture.location(in: self)
        guard isOverVideo(point) else { return }
        focusKeyboard()
        let button: MouseButton = gesture === rightTap ? .right : .left
        sendButton(button, isDown: true, at: point)
        sendButton(button, isDown: false, at: point)
    }

    @objc private func handleTouchMove(_ gesture: UIPanGestureRecognizer) {
        guard canReceiveMouse, pointerButtons.isEmpty, !isTouchDragging,
              gesture.state == .began || gesture.state == .changed else { return }
        let point = gesture.location(in: self)
        let delta = gesture.translation(in: self)
        moveMouse(to: point, from: CGPoint(x: point.x - delta.x, y: point.y - delta.y))
        gesture.setTranslation(.zero, in: self)
    }

    @objc private func handleTouchDrag(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            guard canReceiveMouse, pointerButtons.isEmpty else { return }
            focusKeyboard()
            isTouchDragging = true
            lastDragPoint = gesture.location(in: self)
            sendButton(.left, isDown: true, at: lastDragPoint)
        case .changed:
            guard canReceiveMouse, isTouchDragging else { return }
            let point = gesture.location(in: self)
            moveMouse(to: point, from: lastDragPoint)
            lastDragPoint = point
        case .ended, .cancelled, .failed:
            guard isTouchDragging else { return }
            isTouchDragging = false
            sendButton(.left, isDown: false, at: lastDragPoint)
        default: break
        }
    }

    private func touchScrollOrigin() -> CGPoint {
        let point = touchScroll.location(in: self)
        let translation = touchScroll.translation(in: self)
        return CGPoint(x: point.x - translation.x, y: point.y - translation.y)
    }

    @objc private func handleScroll(_ gesture: UIPanGestureRecognizer) {
        let state = gesture.state
        if state == .began {
            scrollRemainder = .zero
            touchScrollAnchor = gesture === touchScroll ? touchScrollOrigin() : nil
        }
        defer {
            if state == .ended || state == .cancelled || state == .failed {
                scrollRemainder = .zero
                touchScrollAnchor = nil
            }
        }
        guard canReceiveMouse, !isTouchDragging,
              state == .began || state == .changed || state == .ended else { return }
        let delta = gesture.translation(in: self)
        gesture.setTranslation(.zero, in: self)
        let pointsPerWheelStep: CGFloat = 12
        // Match the existing scroll API: positive X scrolls right, positive Y scrolls up.
        let x = -delta.x
        let y = delta.y
        let stepsX: CGFloat
        let stepsY: CGFloat
        if gesture === wheelScroll {
            // A nonzero discrete update is already a wheel pulse; never round it to zero.
            func discreteSteps(_ value: CGFloat) -> CGFloat {
                value == 0 ? 0 : (value < 0 ? -1 : 1) * max(1, abs(value).rounded())
            }
            stepsX = discreteSteps(x / pointsPerWheelStep)
            stepsY = discreteSteps(y / pointsPerWheelStep)
        } else {
            let accumulatedX = x + scrollRemainder.width
            let accumulatedY = y + scrollRemainder.height
            stepsX = (accumulatedX / pointsPerWheelStep).rounded(.towardZero)
            stepsY = (accumulatedY / pointsPerWheelStep).rounded(.towardZero)
            scrollRemainder = CGSize(width: accumulatedX - stepsX * pointsPerWheelStep,
                                     height: accumulatedY - stepsY * pointsPerWheelStep)
        }
        guard stepsX != 0 || stepsY != 0 else { return }
        inputManager?.handleVideoMouseScroll(deltaX: stepsX, deltaY: stepsY, at: touchScrollAnchor,
                                             viewSize: bounds.size, videoSize: videoSize)
        touchScrollAnchor = nil
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        let pointers = touches.filter { $0.type == .indirectPointer }
        guard canReceiveMouse, !isTouchDragging, let touch = pointers.first else { return }
        let point = touch.location(in: self)
        let isStarting = pointerTouches.isEmpty && pointerButtons.isEmpty
        if isStarting {
            guard isOverVideo(point) else { return }
            focusKeyboard()
            lastHoverPoint = nil
        }
        pointerTouches.formUnion(pointers)
        if let mask = event?.buttonMask {
            reconcilePointerButtons(mask, at: point)
        } else if isStarting {
            reconcilePointerButtons(.primary, at: point)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        guard canReceiveMouse, let touch = activePointer(in: touches) else { return }
        let point = touch.location(in: self)
        if let mask = event?.buttonMask { reconcilePointerButtons(mask, at: point) }
        if !pointerButtons.isEmpty { moveMouse(to: point, from: touch.previousLocation(in: self)) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        guard let touch = activePointer(in: touches) else { return }
        pointerTouches.subtract(touches)
        let point = touch.location(in: self)
        if let mask = event?.buttonMask {
            reconcilePointerButtons(mask, at: point)
        } else if pointerTouches.isEmpty {
            reconcilePointerButtons([], at: point)
        }
        if pointerButtons.isEmpty { lastHoverPoint = nil }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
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
        if mask.contains(.secondary) { buttons.append(.right) }
        if mask.contains(.button(3)) { buttons.append(.middle) }
        for button in pointerButtons where !buttons.contains(button) { sendButton(button, isDown: false, at: point) }
        for button in buttons where !pointerButtons.contains(button) { sendButton(button, isDown: true, at: point) }
        pointerButtons = buttons
    }
}

private final class PadSoftwareKeyboardResponder: PadKeyboardResponder, UIKeyInput {
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var autocorrectionType: UITextAutocorrectionType = .no
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var inlinePredictionType: UITextInlinePredictionType = .no
    var mathExpressionCompletionType: UITextMathExpressionCompletionType = .no
    var writingToolsBehavior: UIWritingToolsBehavior = .none

    private var pendingModifiers: UIKeyModifierFlags = [] {
        didSet {
            for (modifier, button) in modifierButtons {
                button.isSelected = pendingModifiers.contains(modifier)
                if button.isSelected {
                    button.accessibilityTraits.insert(.selected)
                } else {
                    button.accessibilityTraits.remove(.selected)
                }
            }
        }
    }
    private var modifierButtons: [(UIKeyModifierFlags, UIButton)] = []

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
        if didResign { clearPendingModifiers() }
        return didResign
    }

    func clearPendingModifiers() { pendingModifiers = [] }

    private func takePendingModifiers() -> UIKeyModifierFlags {
        let modifiers = pendingModifiers
        clearPendingModifiers()
        return modifiers
    }

    private func sendSpecialKey(_ key: UIKeyboardHIDUsage) {
        inputOwner?.sendSpecialKey(key, modifiers: takePendingModifiers())
    }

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
        let specialKeys: [(String, String?, UIKeyboardHIDUsage)] = [
            ("Esc", "Escape", .keyboardEscape), ("Tab", nil, .keyboardTab),
            ("←", "Left Arrow", .keyboardLeftArrow), ("↑", "Up Arrow", .keyboardUpArrow),
            ("↓", "Down Arrow", .keyboardDownArrow), ("→", "Right Arrow", .keyboardRightArrow),
            ("Del", "Forward Delete", .keyboardDeleteForward), ("Home", nil, .keyboardHome),
            ("End", nil, .keyboardEnd), ("PgUp", "Page Up", .keyboardPageUp), ("PgDn", "Page Down", .keyboardPageDown),
            ("Insert", nil, .keyboardInsert),
        ]
        for (title, label, key) in specialKeys {
            addButton(title, accessibilityLabel: label) { [weak self] in self?.sendSpecialKey(key) }
        }
        addButton("Ctrl+Alt+Del", accessibilityLabel: "Control Alt Delete") { [weak self] in
            self?.clearPendingModifiers()
            self?.inputOwner?.sendSpecialKey(.keyboardDeleteForward, modifiers: [.control, .alternate])
        }
        let functionKeys: [UIKeyboardHIDUsage] = [.keyboardF1, .keyboardF2, .keyboardF3, .keyboardF4,
            .keyboardF5, .keyboardF6, .keyboardF7, .keyboardF8, .keyboardF9, .keyboardF10, .keyboardF11, .keyboardF12]
        for (index, key) in functionKeys.enumerated() {
            addButton("F\(index + 1)") { [weak self] in self?.sendSpecialKey(key) }
        }
        return view
    }()
}
#endif
