import CoreGraphics
import Foundation

public enum PadTouchMode: String, CaseIterable, Identifiable, Sendable {
    case trackpad
    case direct

    public static let preferenceKey = "overlook.padTouchMode"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .trackpad: "Trackpad"
        case .direct: "Direct Touch"
        }
    }

    public var symbol: String {
        switch self {
        case .trackpad: "rectangle.and.hand.point.up.left"
        case .direct: "hand.point.up.left"
        }
    }

    public static var defaultMode: PadTouchMode {
        #if os(visionOS)
        .direct
        #else
        .trackpad
        #endif
    }

    public static func resolved(_ rawValue: String?) -> Self {
        rawValue.flatMap(Self.init(rawValue:)) ?? .defaultMode
    }
}

public struct PadTouchPointerModel: Sendable {
    public var mode: PadTouchMode
    public private(set) var virtualPosition: CGPoint?
    public var doubleTapWindow: TimeInterval
    public var doubleTapSlop: CGFloat

    private var moveRemainder = CGSize.zero
    private var lastTapPoint: CGPoint?
    private var lastTapTime: TimeInterval?

    public init(
        mode: PadTouchMode = .defaultMode,
        doubleTapWindow: TimeInterval = 0.30,
        doubleTapSlop: CGFloat = 28
    ) {
        self.mode = mode
        self.doubleTapWindow = doubleTapWindow
        self.doubleTapSlop = doubleTapSlop
    }

    public static func accelerationGain(forSpeedPointsPerSec speed: CGFloat) -> CGFloat {
        guard speed.isFinite, speed > 0 else { return 1.0 }
        let slowSpeed: CGFloat = 80
        let fastSpeed: CGFloat = 900
        let t = max(0, min(1, (speed - slowSpeed) / (fastSpeed - slowSpeed)))
        let eased = t * t * (3 - 2 * t)
        return 1.0 + 1.4 * eased
    }

    @discardableResult
    public mutating func ensureVirtualPosition(in videoRect: CGRect) -> CGPoint {
        guard Self.isValid(videoRect) else {
            return virtualPosition ?? .zero
        }
        if let existing = virtualPosition {
            let clamped = Self.clamp(existing, to: videoRect)
            virtualPosition = clamped
            return clamped
        }
        let center = CGPoint(x: videoRect.midX, y: videoRect.midY)
        virtualPosition = center
        return center
    }

    public mutating func syncIndirectPointer(at point: CGPoint, in videoRect: CGRect) {
        guard Self.isValid(videoRect) else { return }
        virtualPosition = Self.clamp(point, to: videoRect)
        moveRemainder = .zero
    }

    public mutating func clamp(to videoRect: CGRect) {
        guard Self.isValid(videoRect), let existing = virtualPosition else { return }
        virtualPosition = Self.clamp(existing, to: videoRect)
    }

    public mutating func moveRelative(
        delta: CGSize,
        speedPointsPerSec: CGFloat,
        in videoRect: CGRect
    ) -> (position: CGPoint, delta: CGSize) {
        guard Self.isValid(videoRect) else {
            return (virtualPosition ?? .zero, .zero)
        }
        let current = ensureVirtualPosition(in: videoRect)
        let gain = Self.accelerationGain(forSpeedPointsPerSec: speedPointsPerSec)
        let scaledX = delta.width * gain
        let scaledY = delta.height * gain
        let unclamped = CGPoint(x: current.x + scaledX, y: current.y + scaledY)
        let clamped = Self.clamp(unclamped, to: videoRect)
        virtualPosition = clamped

        let appliedX = clamped.x - current.x
        let appliedY = clamped.y - current.y

        let accumulatedX = appliedX + moveRemainder.width
        let accumulatedY = appliedY + moveRemainder.height
        let emitX = accumulatedX.rounded(.towardZero)
        let emitY = accumulatedY.rounded(.towardZero)

        // Drop fractional remainder on an axis once pinned against a video edge.
        moveRemainder = CGSize(
            width: unclamped.x == clamped.x ? accumulatedX - emitX : 0,
            height: unclamped.y == clamped.y ? accumulatedY - emitY : 0
        )
        return (clamped, CGSize(width: emitX, height: emitY))
    }

    public mutating func registerTapUp(at point: CGPoint, time: TimeInterval) {
        lastTapPoint = point
        lastTapTime = time
    }

    public mutating func shouldBeginDoubleTapDrag(at point: CGPoint, time: TimeInterval) -> Bool {
        guard let tapPoint = lastTapPoint, let tapTime = lastTapTime else { return false }
        let elapsed = time - tapTime
        guard elapsed >= 0, elapsed <= doubleTapWindow else {
            lastTapPoint = nil
            lastTapTime = nil
            return false
        }
        guard hypot(point.x - tapPoint.x, point.y - tapPoint.y) <= doubleTapSlop else {
            return false
        }
        lastTapPoint = nil
        lastTapTime = nil
        moveRemainder = .zero
        return true
    }

    public mutating func resetDragGesture() {
        lastTapPoint = nil
        lastTapTime = nil
        moveRemainder = .zero
    }

    private static func isValid(_ rect: CGRect) -> Bool {
        rect.width.isFinite && rect.height.isFinite && rect.width > 0 && rect.height > 0 &&
            rect.minX.isFinite && rect.minY.isFinite
    }

    private static func clamp(_ point: CGPoint, to rect: CGRect) -> CGPoint {
        CGPoint(
            x: max(rect.minX, min(rect.maxX, point.x)),
            y: max(rect.minY, min(rect.maxY, point.y))
        )
    }
}
