import CoreGraphics
import Testing
@testable import OverlookUI

struct PinchAnchorTests {
    @Test func nearbyPinchKeepsCursorButNewTargetUsesPinchOrigin() {
        let origin = CGPoint(x: 105, y: 104)
        let cursor = CGPoint(x: 100, y: 100)
        #expect(PinchAnchor(origin: origin, cursor: cursor).target == cursor)
        #expect(PinchAnchor(origin: origin, cursor: nil).target == origin)
        #expect(PinchAnchor(origin: origin, cursor: CGPoint(x: 120, y: 104)).target == origin)
    }

    @Test func pinchDriftIsIgnoredUntilDeliberateDragEvenWhenSnapped() {
        let origin = CGPoint(x: 106, y: 100)
        var pinch = PinchAnchor(origin: origin, cursor: CGPoint(x: 100, y: 100))
        let jitter = pinch.allowsDrag(to: CGPoint(x: 111, y: 102))
        let drag = pinch.allowsDrag(to: CGPoint(x: 117, y: 102))
        let returnToOrigin = pinch.allowsDrag(to: origin)
        #expect(!jitter)
        #expect(drag)
        #expect(returnToOrigin)
    }
}
