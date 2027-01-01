import CoreGraphics
import Foundation
import OverlookInput
import Testing

struct PadTouchPointerModelTests {
    private let videoRect = CGRect(x: 40, y: 20, width: 800, height: 600)

    @Test func defaultsToPlatformModeWithLazyCenterPosition() {
        #if os(visionOS)
        let expectedDefault: PadTouchMode = .direct
        #else
        let expectedDefault: PadTouchMode = .trackpad
        #endif
        var model = PadTouchPointerModel()
        #expect(PadTouchMode.defaultMode == expectedDefault)
        #expect(PadTouchMode.resolved(nil) == expectedDefault)
        #expect(model.mode == expectedDefault)
        #expect(model.virtualPosition == nil)
        #expect(model.doubleTapWindow == 0.30)
        #expect(model.doubleTapSlop == 28)
        #expect(PadTouchMode.resolved("invalid") == expectedDefault)
        #expect(PadTouchMode.resolved("direct") == .direct)
        #expect(PadTouchMode.resolved("trackpad") == .trackpad)

        let center = model.ensureVirtualPosition(in: videoRect)
        #expect(center == CGPoint(x: videoRect.midX, y: videoRect.midY))
        #expect(model.virtualPosition == center)
    }

    @Test func syncIndirectPointerClampsAndUpdatesVirtualPosition() {
        var model = PadTouchPointerModel()
        model.syncIndirectPointer(at: CGPoint(x: 1200, y: -50), in: videoRect)
        #expect(model.virtualPosition == CGPoint(x: videoRect.maxX, y: videoRect.minY))

        model.syncIndirectPointer(at: CGPoint(x: 200, y: 300), in: videoRect)
        #expect(model.virtualPosition == CGPoint(x: 200, y: 300))

        // Trackpad movement resumes right where the hardware pointer stopped.
        let moved = model.moveRelative(delta: CGSize(width: 10, height: -5), speedPointsPerSec: 40, in: videoRect)
        #expect(moved.position == CGPoint(x: 210, y: 295))
        #expect(moved.delta == CGSize(width: 10, height: -5))
    }

    @Test func clampFollowsVideoResizeAndLeavesNilUnset() {
        var unset = PadTouchPointerModel()
        unset.clamp(to: videoRect)
        #expect(unset.virtualPosition == nil)

        var model = PadTouchPointerModel()
        model.syncIndirectPointer(at: CGPoint(x: 780, y: 590), in: videoRect)

        let smaller = CGRect(x: 100, y: 50, width: 400, height: 300)
        model.clamp(to: smaller)
        #expect(model.virtualPosition == CGPoint(x: smaller.maxX, y: smaller.maxY))

        model.clamp(to: .zero)
        #expect(model.virtualPosition == CGPoint(x: smaller.maxX, y: smaller.maxY))
    }

    @Test func accelerationCurveScalesSmoothlyFromSlowToFast() {
        #expect(PadTouchPointerModel.accelerationGain(forSpeedPointsPerSec: 0) == 1.0)
        #expect(PadTouchPointerModel.accelerationGain(forSpeedPointsPerSec: 60) == 1.0)
        let mid = PadTouchPointerModel.accelerationGain(forSpeedPointsPerSec: 490)
        #expect(mid > 1.5 && mid < 1.9)
        let fast = PadTouchPointerModel.accelerationGain(forSpeedPointsPerSec: 1200)
        #expect(abs(fast - 2.4) < 0.001)

        var slowModel = PadTouchPointerModel()
        let slowMove = slowModel.moveRelative(delta: CGSize(width: 10, height: 5), speedPointsPerSec: 50, in: videoRect)
        #expect(slowMove.position == CGPoint(x: videoRect.midX + 10, y: videoRect.midY + 5))
        #expect(slowMove.delta == CGSize(width: 10, height: 5))

        var fastModel = PadTouchPointerModel()
        let fastMove = fastModel.moveRelative(delta: CGSize(width: 10, height: 5), speedPointsPerSec: 1200, in: videoRect)
        #expect(abs(fastMove.position.x - (videoRect.midX + 24)) < 0.001)
        #expect(abs(fastMove.position.y - (videoRect.midY + 12)) < 0.001)
        #expect(fastMove.delta == CGSize(width: 24, height: 12))
    }

    @Test func moveRelativeAccumulatesSubPointRemaindersAndClearsAtEdges() {
        var model = PadTouchPointerModel()
        _ = model.ensureVirtualPosition(in: videoRect)

        let m1 = model.moveRelative(delta: CGSize(width: 0.4, height: 0), speedPointsPerSec: 20, in: videoRect)
        let m2 = model.moveRelative(delta: CGSize(width: 0.4, height: 0), speedPointsPerSec: 20, in: videoRect)
        let m3 = model.moveRelative(delta: CGSize(width: 0.4, height: 0), speedPointsPerSec: 20, in: videoRect)
        #expect(m1.delta == .zero)
        #expect(m2.delta == .zero)
        #expect(m3.delta == CGSize(width: 1, height: 0))
        #expect(abs(m3.position.x - (videoRect.midX + 1.2)) < 0.001)

        // Pin against right edge, then move back by a sub-point amount: stale remainder must not carry over.
        let edge = model.moveRelative(delta: CGSize(width: 1000, height: 0), speedPointsPerSec: 20, in: videoRect)
        #expect(edge.position.x == videoRect.maxX)

        let back = model.moveRelative(delta: CGSize(width: -0.4, height: 0), speedPointsPerSec: 20, in: videoRect)
        #expect(back.delta == .zero)
        #expect(abs(back.position.x - (videoRect.maxX - 0.4)) < 0.001)
    }

    @Test func doubleTapDragStateTransitions() {
        var model = PadTouchPointerModel(doubleTapWindow: 0.30, doubleTapSlop: 28)
        let origin = CGPoint(x: 200, y: 200)

        let noPriorTap = model.shouldBeginDoubleTapDrag(at: origin, time: 1.0)
        #expect(!noPriorTap)

        // Inside window and slop: succeeds once, then consumes pending tap.
        model.registerTapUp(at: origin, time: 1.0)
        let insideWindowAndSlop = model.shouldBeginDoubleTapDrag(at: CGPoint(x: 220, y: 215), time: 1.25)
        let consumedAfterBegin = model.shouldBeginDoubleTapDrag(at: origin, time: 1.28)
        #expect(insideWindowAndSlop)
        #expect(!consumedAfterBegin)

        // Outside slop: rejected.
        model.registerTapUp(at: origin, time: 2.0)
        let outsideSlop = model.shouldBeginDoubleTapDrag(at: CGPoint(x: 235, y: 200), time: 2.1)
        #expect(!outsideSlop)

        // Outside time window: rejected and cleared.
        model.registerTapUp(at: origin, time: 3.0)
        let outsideWindow = model.shouldBeginDoubleTapDrag(at: origin, time: 3.31)
        let clearedAfterExpiry = model.shouldBeginDoubleTapDrag(at: origin, time: 3.2)
        #expect(!outsideWindow)
        #expect(!clearedAfterExpiry)

        // Reset clears pending tap state and fractional remainder.
        model.syncIndirectPointer(at: origin, in: videoRect)
        _ = model.moveRelative(delta: CGSize(width: 0.6, height: 0), speedPointsPerSec: 20, in: videoRect)
        model.registerTapUp(at: origin, time: 4.0)
        model.resetDragGesture()
        let afterResetBegin = model.shouldBeginDoubleTapDrag(at: origin, time: 4.1)
        #expect(!afterResetBegin)
        let afterReset = model.moveRelative(delta: CGSize(width: 0.5, height: 0), speedPointsPerSec: 20, in: videoRect)
        #expect(afterReset.delta == .zero)
    }
}
