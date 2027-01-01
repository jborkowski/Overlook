import CoreGraphics
import Testing
@testable import OverlookUI

struct ViewerGestureTests {
    @Test func triplePinchAlternatesMotionWithoutRemoteClicks() {
        var sequence = PinchSequence()
        let point = CGPoint(x: 85, y: 120)
        #expect(sequence.motion(from: point, dragSlop: 28) == .pointer)
        for expected in [PinchSequence.Motion.scroll, .pointer] {
            let first = sequence.tap(at: point, time: 1)
            #expect(sequence.continues(at: 1.2, within: 0.3))
            let second = sequence.tap(at: point, time: 1.25)
            #expect(sequence.continues(at: 1.45, within: 0.3))
            let third = sequence.tap(at: point, time: 1.5)
            #expect([first, second, third] == [false, false, true])
            #expect(sequence.takeClicks().isEmpty)
            #expect(sequence.motion(from: point, dragSlop: 28) == expected)
        }
    }

    @Test func interruptedPinchesPreserveClicksAndDragIntent() {
        var sequence = PinchSequence()
        let point = CGPoint(x: 85, y: 120)
        _ = sequence.tap(at: point, time: 1)
        #expect(!sequence.continues(at: 1.31, within: 0.3))
        #expect(sequence.takeClicks() == [point])
        _ = sequence.tap(at: point, time: 2)
        #expect(sequence.motion(from: CGPoint(x: 86, y: 118), dragSlop: 28) == .drag)
        #expect(sequence.motion(from: .zero, dragSlop: 28) == .pointer)
        _ = sequence.tap(at: point, time: 2.2)
        #expect(sequence.takeClicks() == [point, point])
        #expect(sequence.takeClicks().isEmpty)
    }

    @Test func scrollAccumulatesBothAxesAndRespectsSpeed() {
        var wheel = GestureWheel()
        let first = wheel.steps(for: CGPoint(x: -8, y: 7), speed: 1)
        let second = wheel.steps(for: CGPoint(x: -6, y: 8), speed: 1)
        let reversed = wheel.steps(for: CGPoint(x: 7, y: -8), speed: 2)
        #expect(first == .zero)
        #expect(second == CGPoint(x: -1, y: 1))
        #expect(reversed == CGPoint(x: 1, y: -1))
    }

    @Test func flickCoastsToRestWithoutDoublingAtHighRefreshRates() {
        func distance(speed: CGFloat, fps: Double) -> CGPoint {
            var wheel = GestureWheel()
            wheel.fling(velocity: CGPoint(x: -speed, y: speed / 2))
            var result = CGPoint.zero
            for _ in 0..<Int(fps) {
                guard let step = wheel.coast(seconds: 1 / fps, speed: 1) else { return result }
                result.x += step.x
                result.y += step.y
            }
            Issue.record("Fling failed to settle within one second")
            return result
        }
        let normal = distance(speed: 900, fps: 60)
        #expect(normal.x < 0 && normal.y > 0)
        #expect(normal == distance(speed: 900, fps: 120))
        #expect(distance(speed: 50, fps: 60) == .zero)
        #expect(abs(distance(speed: 50_000, fps: 60).x) < 25)
    }

    @Test func zoomAndPanKeepRemoteInputOnTheVisiblePixel() {
        let size = CGSize(width: 1000, height: 800)
        let video = CGSize(width: 1600, height: 900)
        let anchor = CGPoint(x: 360, y: 450)
        var viewport = ViewerViewport()
        viewport.update(factor: 2, anchor: anchor, in: size, video: video)
        #expect(viewport.unscaled(anchor, in: size) == anchor)
        viewport.update(translation: CGPoint(x: 60, y: -30), in: size, video: video)
        let moved = CGPoint(x: 420, y: 420)
        #expect(viewport.projected(anchor, in: size) == moved)
        #expect(viewport.unscaled(moved, in: size) == anchor)
        viewport.update(factor: 5, translation: CGPoint(x: 5000, y: -5000), in: size, video: video)
        let rect = viewport.videoRect(in: size, video: video)
        #expect(viewport.scale == 4)
        #expect(rect.minX == 0 && rect.maxY == size.height)
        viewport.update(factor: 0.1, in: size, video: video)
        #expect(viewport == ViewerViewport())
    }
}
