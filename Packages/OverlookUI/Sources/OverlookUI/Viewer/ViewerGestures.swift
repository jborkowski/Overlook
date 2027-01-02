import SwiftUI
import OverlookInput

struct ViewerGesturePreferences: DynamicProperty {
    @AppStorage("overlook.scrollSpeed") var scrollSpeed = 1.0
    @AppStorage("overlook.panWhenZoomed") var panWhenZoomed = true
    @AppStorage("overlook.middleSecondary") var middleSecondary = false
    #if os(macOS)
    @AppStorage("overlook.trackpadMiddleDrag") var threeFingerDrag = false
    #else
    @AppStorage("overlook.trackpadSpeed") var trackpadSpeed = 1.0
    #if os(visionOS)
    @AppStorage("overlook.dragDelay") var dragDelay = 0.5
    @AppStorage("overlook.menuDelayAfterRing") var menuDelayAfterRing = 1.0
    @AppStorage("overlook.middleHold") var middleHold = false
    #else
    @AppStorage("overlook.dragDelay") var dragDelay = 0.25
    @AppStorage("overlook.threeFingerDrag") var threeFingerDrag = true
    #endif
    #endif
}

struct PinchSequence {
    enum Motion { case pointer, scroll, drag }

    private(set) var scrolling = false
    private var taps: [CGPoint] = []
    private var lastRelease: TimeInterval = 0

    var pending: Bool { !taps.isEmpty }

    func continues(at time: TimeInterval, within interval: TimeInterval) -> Bool {
        pending && time - lastRelease <= interval
    }

    // Clicks sent to the KVM can't be retracted if a third pinch follows.
    mutating func tap(at point: CGPoint, time: TimeInterval) -> Bool {
        lastRelease = time
        taps.append(point)
        guard taps.count == 3 else { return false }
        taps.removeAll()
        scrolling.toggle()
        return true
    }

    func motion(from origin: CGPoint, dragSlop: CGFloat) -> Motion {
        if taps.count == 1, let first = taps.first,
           hypot(first.x - origin.x, first.y - origin.y) <= dragSlop {
            return .drag
        }
        return scrolling ? .scroll : .pointer
    }

    mutating func takeClicks() -> [CGPoint] {
        defer { taps.removeAll() }
        return taps
    }
}

/// Continuous gestures report points; the KVM wheel accepts whole detents.
struct GestureWheel {
    private var remainder = CGPoint.zero
    private var velocity = CGPoint.zero

    mutating func steps(for delta: CGPoint, speed: Double) -> CGPoint {
        let factor = speed / 12
        remainder.x += delta.x * factor
        remainder.y += delta.y * factor
        let steps = CGPoint(x: remainder.x.rounded(.towardZero), y: remainder.y.rounded(.towardZero))
        remainder.x -= steps.x
        remainder.y -= steps.y
        return steps
    }

    mutating func fling(velocity: CGPoint) {
        let speed = hypot(velocity.x, velocity.y)
        guard speed.isFinite, speed > 120 else {
            self.velocity = .zero
            return
        }
        let factor = min(1, 1800 / speed)
        self.velocity = CGPoint(x: velocity.x * factor, y: velocity.y * factor)
    }

    mutating func coast(seconds: Double, speed: Double) -> CGPoint? {
        guard hypot(velocity.x, velocity.y) > 30, seconds > 0, seconds < 0.1 else { return nil }
        // Integrate the decay so distance doesn't depend on display refresh rate.
        let decay = exp(-6 * seconds)
        let distance = (1 - decay) / 6
        let delta = CGPoint(x: velocity.x * distance, y: velocity.y * distance)
        velocity = CGPoint(x: velocity.x * decay, y: velocity.y * decay)
        return steps(for: delta, speed: speed)
    }
}

/// All geometry is in top-left view coordinates, including on AppKit.
struct ViewerViewport: Equatable {
    private(set) var scale: CGFloat = 1
    private(set) var offset = CGPoint.zero

    func videoRect(in size: CGSize, video: CGSize?) -> CGRect {
        let fit = InputManager.videoContentRect(viewSize: size, videoSize: video)
        return CGRect(x: fit.midX + offset.x - fit.width * scale / 2,
                      y: fit.midY + offset.y - fit.height * scale / 2,
                      width: fit.width * scale, height: fit.height * scale)
    }

    func unscaled(_ point: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(x: (point.x - size.width / 2 - offset.x) / scale + size.width / 2,
                y: (point.y - size.height / 2 - offset.y) / scale + size.height / 2)
    }

    func projected(_ point: CGPoint, in size: CGSize) -> CGPoint {
        CGPoint(x: (point.x - size.width / 2) * scale + size.width / 2 + offset.x,
                y: (point.y - size.height / 2) * scale + size.height / 2 + offset.y)
    }

    mutating func update(factor: CGFloat = 1, anchor: CGPoint = .zero, translation: CGPoint = .zero,
                         in size: CGSize, video: CGSize?) {
        guard size.width > 0, size.height > 0, factor.isFinite, factor > 0 else { return }
        let focus = unscaled(anchor, in: size)
        scale = min(4, max(1, scale * factor))
        let fit = InputManager.videoContentRect(viewSize: size, videoSize: video)
        let limitX = max(0, (fit.width * scale - size.width) / 2)
        let limitY = max(0, (fit.height * scale - size.height) / 2)
        let x = anchor.x + translation.x - fit.midX - (focus.x - fit.midX) * scale
        let y = anchor.y + translation.y - fit.midY - (focus.y - fit.midY) * scale
        offset = CGPoint(x: min(limitX, max(-limitX, x)), y: min(limitY, max(-limitY, y)))
    }
}
