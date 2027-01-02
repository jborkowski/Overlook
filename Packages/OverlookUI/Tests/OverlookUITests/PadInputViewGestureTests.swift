#if os(iOS) || os(visionOS)
import CoreGraphics
import Testing
import UIKit
@testable import OverlookUI

@MainActor
struct PadInputViewGestureTests {
    private final class SyntheticTouch: UITouch {
        private let touchTypeValue: UITouch.TouchType
        private var touchPhaseValue: UITouch.Phase
        private var currentLocation: CGPoint
        private var previousLocationPoint: CGPoint

        init(
            type: UITouch.TouchType,
            phase: UITouch.Phase = .began,
            location: CGPoint,
            previousLocation: CGPoint? = nil
        ) {
            self.touchTypeValue = type
            self.touchPhaseValue = phase
            self.currentLocation = location
            self.previousLocationPoint = previousLocation ?? location
            super.init()
        }

        override var type: UITouch.TouchType { touchTypeValue }
        override var phase: UITouch.Phase { touchPhaseValue }

        override func location(in view: UIView?) -> CGPoint { currentLocation }
        override func previousLocation(in view: UIView?) -> CGPoint { previousLocationPoint }

        func update(location: CGPoint, phase: UITouch.Phase) {
            previousLocationPoint = currentLocation
            currentLocation = location
            touchPhaseValue = phase
        }
    }

    private final class SyntheticEvent: UIEvent {
        private let maskValue: UIEvent.ButtonMask
        private let touchesValue: Set<UITouch>?

        init(buttonMask: UIEvent.ButtonMask = [], allTouches: Set<UITouch>? = nil) {
            self.maskValue = buttonMask
            self.touchesValue = allTouches
            super.init()
        }

        override var buttonMask: UIEvent.ButtonMask { maskValue }
        override var allTouches: Set<UITouch>? { touchesValue }
    }

    private final class SyntheticKey: UIKey {
        private let usageValue: UIKeyboardHIDUsage
        private let flagsValue: UIKeyModifierFlags
        private let charactersValue: String

        init(
            keyCode: UIKeyboardHIDUsage,
            modifierFlags: UIKeyModifierFlags = [],
            characters: String = ""
        ) {
            self.usageValue = keyCode
            self.flagsValue = modifierFlags
            self.charactersValue = characters
            super.init()
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override var keyCode: UIKeyboardHIDUsage { usageValue }
        override var modifierFlags: UIKeyModifierFlags { flagsValue }
        override var characters: String { charactersValue }
        override var charactersIgnoringModifiers: String { charactersValue }
    }

    private var spatialTouchType: UITouch.TouchType {
        #if os(visionOS)
        .indirect
        #else
        .direct
        #endif
    }

    @Test func indirectPointerEmptyButtonMaskEmitsZeroButtonEvents() {
        let session = PadInputTestSession(touchMode: .direct)
        let pointerTouch = SyntheticTouch(type: .indirectPointer, phase: .began, location: CGPoint(x: 400, y: 300))
        let emptyMaskEvent = SyntheticEvent(buttonMask: [], allTouches: [pointerTouch])

        session.container.touchesBegan([pointerTouch], with: emptyMaskEvent)
        #expect(session.mouseButtonEvents.isEmpty)

        pointerTouch.update(location: CGPoint(x: 410, y: 305), phase: .ended)
        session.container.touchesEnded([pointerTouch], with: emptyMaskEvent)
        #expect(session.mouseButtonEvents.isEmpty)

        // Contrast with an explicit primary button mask, which emits down then up.
        let clickTouch = SyntheticTouch(type: .indirectPointer, phase: .began, location: CGPoint(x: 400, y: 300))
        let primaryMaskEvent = SyntheticEvent(buttonMask: .primary, allTouches: [clickTouch])
        session.container.touchesBegan([clickTouch], with: primaryMaskEvent)
        clickTouch.update(location: CGPoint(x: 400, y: 300), phase: .ended)
        session.container.touchesEnded([clickTouch], with: SyntheticEvent(buttonMask: [], allTouches: [clickTouch]))

        #expect(session.mouseButtonEvents.count == 2)
        if case .mouseButton(let btn, let isDown, _, _) = session.mouseButtonEvents.first {
            #expect(btn == "left" && isDown)
        } else {
            Issue.record("Expected mouseButton down")
        }
        if case .mouseButton(let btn, let isDown, _, _) = session.mouseButtonEvents.last {
            #expect(btn == "left" && !isDown)
        } else {
            Issue.record("Expected mouseButton up")
        }
    }

    @Test func resigningOrDisablingKeyboardCaptureReleasesHeldHardwareKeys() {
        let session = PadInputTestSession()
        let shiftedA = SyntheticKey(keyCode: .keyboardA, modifierFlags: .shift, characters: "A")
        let keyShift = SyntheticKey(keyCode: .keyboardLeftShift, modifierFlags: .shift)

        #expect(session.container.handleHardwareKey(keyShift, isDown: true))
        #expect(session.container.handleHardwareKey(shiftedA, isDown: true))
        #expect(session.keyboardEvents.filter {
            if case .keyboard(_, _, let isDown, _) = $0 { return isDown }
            return false
        }.count == 2)

        // Disabling keyboard capture triggers resignKeyboard() -> releaseHardwareKeys()
        // even while isKeyboardCaptureEnabled is already false.
        session.configure(isKeyboardCaptureEnabled: false)
        let releasedKeys = session.keyboardEvents.compactMap { event -> (String?, Bool)? in
            guard case .keyboard(let hid, _, let isDown, _) = event, !isDown else { return nil }
            return (hid, isDown)
        }
        #expect(releasedKeys.count == 2)
        #expect(releasedKeys.map(\.0) == ["KeyA", "ShiftLeft"])

        // Also verify explicit key-up via handleHardwareKey succeeds when capture is disabled.
        session.clearEvents()
        session.configure(isKeyboardCaptureEnabled: true)
        let keyA = SyntheticKey(keyCode: .keyboardA, characters: "a")
        #expect(session.container.handleHardwareKey(keyA, isDown: true))
        session.inputManager.isKeyboardCaptureEnabled = false
        #expect(session.container.handleHardwareKey(keyA, isDown: false))
        #expect(session.keyboardEvents.last == .keyboard(hidKey: "KeyA", keyCode: 0, isDown: false, modifiers: 0))
    }

    #if os(visionOS)
    @Test func stationaryReleaseClicksOnlyBeforeTheConfiguredHoldDelay() {
        let session = PadInputTestSession()
        var now: TimeInterval = 0
        session.container.currentTimeForTesting = { now }
        let point = CGPoint(x: 300, y: 300)

        for (type, delay) in [(UITouch.TouchType.direct, 0.5), (.indirect, 0.75)] {
            session.container.touchDrag.minimumPressDuration = delay
            for duration in [delay - 0.05, delay + 0.05] {
                session.clearEvents()
                now += 1
                let touch = SyntheticTouch(type: type, location: point)
                session.container.touchesBegan([touch], with: nil)
                now += duration
                touch.update(location: point, phase: .ended)
                session.container.touchesEnded([touch], with: nil)
                #expect(session.mouseButtonEvents.count == (duration < delay ? 2 : 0))
            }
        }
    }

    @Test func pinchAndHoldMenuIdentifiesPasteToVisionOS() throws {
        let session = PadInputTestSession()
        let menu = try #require(session.container.editMenuInteraction(
            UIEditMenuInteraction(delegate: session.container),
            menuFor: UIEditMenuConfiguration(identifier: nil, sourcePoint: .zero),
            suggestedActions: []
        ))
        let paste = try #require(menu.children.compactMap { $0 as? UIAction }.first { $0.identifier == .paste })
        #expect(paste.attributes.contains(.disabled))
    }

    @Test func visionOSExtraModifiersPressAndReleaseWithoutStuckState() {
        let session = PadInputTestSession()
        let physicalShift = SyntheticKey(keyCode: .keyboardLeftShift, modifierFlags: .shift)
        let keyC = SyntheticKey(keyCode: .keyboardC, modifierFlags: .shift, characters: "c")

        #expect(session.container.handleHardwareKey(physicalShift, isDown: true))
        session.pendingModifiers = [.command]

        #expect(session.container.handleHardwareKey(keyC, isDown: true))
        #expect(session.pendingModifiers.isEmpty)

        // Physical release of C releases both C and synthetic Command, leaving physical Shift held.
        #expect(session.container.handleHardwareKey(keyC, isDown: false))

        let eventsAfterKeyUp = session.keyboardEvents
        let downHIDs = eventsAfterKeyUp.compactMap { event -> String? in
            guard case .keyboard(let hid, _, true, _) = event else { return nil }
            return hid
        }
        let upHIDs = eventsAfterKeyUp.compactMap { event -> String? in
            guard case .keyboard(let hid, _, false, _) = event else { return nil }
            return hid
        }
        #expect(downHIDs == ["ShiftLeft", "MetaLeft", "KeyC"])
        #expect(upHIDs == ["KeyC", "MetaLeft"])

        // Releasing physical Shift clears the last held modifier.
        #expect(session.container.handleHardwareKey(physicalShift, isDown: false))
        let finalUpHIDs = session.keyboardEvents.compactMap { event -> String? in
            guard case .keyboard(let hid, _, false, _) = event else { return nil }
            return hid
        }
        #expect(finalUpHIDs == ["KeyC", "MetaLeft", "ShiftLeft"])
    }

    @Test func nextPinchRightClickEmitsSingleRightTapAndClearsFlag() {
        let session = PadInputTestSession(touchMode: .trackpad)
        session.nextPinchRightClick = true
        session.configure()
        var now: TimeInterval = 1.0
        session.container.currentTimeForTesting = { now }

        let p = CGPoint(x: 300, y: 300)
        let touch = SyntheticTouch(type: .indirect, phase: .began, location: p)
        session.container.touchesBegan([touch], with: nil)
        now += 0.05
        touch.update(location: p, phase: .ended)
        session.container.touchesEnded([touch], with: nil)

        #expect(!session.nextPinchRightClick)
        #expect(session.mouseButtonEvents.count == 2)
        if case .mouseButton(let btn, let isDown, _, _) = session.mouseButtonEvents[0] {
            #expect(btn == "right" && isDown)
        } else {
            Issue.record("Expected right button down")
        }
        if case .mouseButton(let btn, let isDown, _, _) = session.mouseButtonEvents[1] {
            #expect(btn == "right" && !isDown)
        } else {
            Issue.record("Expected right button up")
        }

        // A follow-up left pinch within 0.30s moving > 8 pt must not arm double-tap or drag.
        now = 1.17
        let followUp = SyntheticTouch(type: .indirect, phase: .began, location: p)
        session.container.touchesBegan([followUp], with: nil)
        #expect(!session.container.spatialClickState.isArmedSecondTap)
        #expect(session.container.spatialClickState.isTrackingFirstTap)

        now = 1.20
        followUp.update(location: CGPoint(x: 310, y: 300), phase: .moved)
        session.container.touchesMoved([followUp], with: nil)
        #expect(!session.container.spatialClickState.isDoubleTapDragging)
        #expect(session.mouseButtonEvents.count == 2)

        now = 1.22
        followUp.update(location: CGPoint(x: 314, y: 300), phase: .moved)
        session.container.touchesMoved([followUp], with: nil)
        #expect(session.container.spatialClickState.isMoving)

        now = 1.25
        followUp.update(location: CGPoint(x: 314, y: 300), phase: .ended)
        session.container.touchesEnded([followUp], with: nil)
        #expect(session.mouseButtonEvents.count == 2)
    }
    #endif

    @Test func spatialSingleTapBounceSuppressionAndDoubleTap() {
        let session = PadInputTestSession(touchMode: .trackpad)
        var now: TimeInterval = 1.0
        session.container.currentTimeForTesting = { now }
        let p1 = CGPoint(x: 200, y: 200)

        // 1. Single tap -> 1 click (down + up).
        let t1 = SyntheticTouch(type: spatialTouchType, phase: .began, location: p1)
        session.container.touchesBegan([t1], with: nil)
        #expect(session.container.spatialClickState.isTrackingFirstTap)
        now += 0.05
        t1.update(location: CGPoint(x: 204, y: 202), phase: .ended)
        session.container.touchesEnded([t1], with: nil)
        #expect(session.mouseButtonEvents.count == 2)

        #if os(visionOS)
        // 2. Micro-bounce (< 45 ms on .indirect) is suppressed without emitting a second click.
        now += 0.020
        let bounce = SyntheticTouch(type: .indirect, phase: .began, location: p1)
        session.container.touchesBegan([bounce], with: nil)
        #expect(session.container.spatialClickState.isSuppressingBounce)
        #expect(!session.container.gestureRecognizerShouldBegin(session.container.touchMove))
        #expect(!session.container.gestureRecognizerShouldBegin(session.container.touchDrag))
        now += 0.015
        bounce.update(location: p1, phase: .ended)
        session.container.touchesEnded([bounce], with: nil)
        #expect(session.mouseButtonEvents.count == 2)
        #endif

        // 3. Double-tap within 0.30s -> 2 clean taps (no drag).
        session.clearEvents()
        now = 5.0
        let d1 = SyntheticTouch(type: spatialTouchType, phase: .began, location: p1)
        session.container.touchesBegan([d1], with: nil)
        now += 0.04
        d1.update(location: p1, phase: .ended)
        session.container.touchesEnded([d1], with: nil)

        now += 0.12
        let d2 = SyntheticTouch(type: spatialTouchType, phase: .began, location: CGPoint(x: 205, y: 204))
        session.container.touchesBegan([d2], with: nil)
        #expect(session.container.spatialClickState.isArmedSecondTap)
        #expect(!session.container.gestureRecognizerShouldBegin(session.container.touchMove))
        #expect(!session.container.gestureRecognizerShouldBegin(session.container.touchDrag))
        // Still only tap 1 emitted until tap 2 lifts or drags.
        #expect(session.mouseButtonEvents.count == 2)

        now += 0.05
        d2.update(location: CGPoint(x: 206, y: 204), phase: .ended)
        session.container.touchesEnded([d2], with: nil)
        #expect(session.mouseButtonEvents.count == 4)
        let states = session.mouseButtonEvents.map { event -> Bool in
            guard case .mouseButton(_, let isDown, _, _) = event else { return false }
            return isDown
        }
        #expect(states == [true, false, true, false])
    }

    @Test func spatialDoubleTapDragByMovementAndHoldTimer() async throws {
        let session = PadInputTestSession(touchMode: .trackpad)
        var now: TimeInterval = 1.0
        session.container.currentTimeForTesting = { now }
        let p1 = CGPoint(x: 250, y: 250)

        // Tap 1 + Tap 2 moving > 8 pt enters double-tap-drag.
        let t1 = SyntheticTouch(type: spatialTouchType, phase: .began, location: p1)
        session.container.touchesBegan([t1], with: nil)
        now += 0.04
        t1.update(location: p1, phase: .ended)
        session.container.touchesEnded([t1], with: nil)

        now += 0.10
        let t2 = SyntheticTouch(type: spatialTouchType, phase: .began, location: p1)
        session.container.touchesBegan([t2], with: nil)
        #expect(session.container.spatialClickState.isArmedSecondTap)

        now += 0.03
        t2.update(location: CGPoint(x: 262, y: 250), phase: .moved)
        session.container.touchesMoved([t2], with: nil)
        #expect(session.container.spatialClickState.isDoubleTapDragging)
        #expect(session.mouseButtonEvents.count == 3)
        if case .mouseButton(let btn, let isDown, _, _) = session.mouseButtonEvents[2] {
            #expect(btn == "left" && isDown)
        } else {
            Issue.record("Expected drag down")
        }

        now += 0.05
        t2.update(location: CGPoint(x: 290, y: 270), phase: .moved)
        session.container.touchesMoved([t2], with: nil)
        now += 0.05
        t2.update(location: CGPoint(x: 290, y: 270), phase: .ended)
        session.container.touchesEnded([t2], with: nil)
        #expect(!session.container.spatialClickState.isDoubleTapDragging)
        #expect(session.mouseButtonEvents.count == 4)
        if case .mouseButton(let btn, let isDown, _, _) = session.mouseButtonEvents[3] {
            #expect(btn == "left" && !isDown)
        } else {
            Issue.record("Expected drag up")
        }

        // Hold timer (>= 0.12 s) transitions .armedSecondTap -> .doubleTapDragging -> down..up.
        session.clearEvents()
        session.container.currentTimeForTesting = nil
        let h1 = SyntheticTouch(type: spatialTouchType, phase: .began, location: p1)
        session.container.touchesBegan([h1], with: nil)
        try await Task.sleep(for: .milliseconds(30))
        h1.update(location: p1, phase: .ended)
        session.container.touchesEnded([h1], with: nil)

        try await Task.sleep(for: .milliseconds(80))
        let h2 = SyntheticTouch(type: spatialTouchType, phase: .began, location: p1)
        session.container.touchesBegan([h2], with: nil)
        #expect(session.container.spatialClickState.isArmedSecondTap)

        let deadline = ContinuousClock.now + .milliseconds(500)
        while !session.container.spatialClickState.isDoubleTapDragging, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(session.container.spatialClickState.isDoubleTapDragging)
        #expect(session.mouseButtonEvents.count == 3)

        h2.update(location: p1, phase: .ended)
        session.container.touchesEnded([h2], with: nil)
        #expect(session.mouseButtonEvents.count == 4)
    }

    @Test func touchMoveIsNotBlockedBy22PtTapDeadzone() {
        let session = PadInputTestSession(touchMode: .trackpad)
        var now: TimeInterval = 1.0
        session.container.currentTimeForTesting = { now }

        #expect(!session.container.touchMove.cancelsTouchesInView)
        #expect(session.container.gestureRecognizerShouldBegin(session.container.touchMove))

        let start = CGPoint(x: 300, y: 300)
        let touch = SyntheticTouch(type: spatialTouchType, phase: .began, location: start)
        session.container.touchesBegan([touch], with: nil)
        #expect(session.container.spatialClickState.isTrackingFirstTap)
        // Crucial: touchMove is allowed during .trackingFirstTap (no 22 pt require(toFail:) block).
        #expect(session.container.gestureRecognizerShouldBegin(session.container.touchMove))

        // Moving past firstTapMoveThreshold (12 pt on .indirect, 8 pt on .direct) transitions to .moving.
        now += 0.03
        let movedPoint = CGPoint(x: 313, y: 300)
        touch.update(location: movedPoint, phase: .moved)
        session.container.touchesMoved([touch], with: nil)
        #expect(session.container.spatialClickState.isMoving)
        #expect(session.container.gestureRecognizerShouldBegin(session.container.touchMove))

        now += 0.03
        touch.update(location: movedPoint, phase: .ended)
        session.container.touchesEnded([touch], with: nil)
        #expect(session.mouseButtonEvents.isEmpty)
    }
}
#endif
