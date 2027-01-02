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

    public static let defaultMode: PadTouchMode = .trackpad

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

public enum SpatialTouchKind: Sendable, Equatable {
    case direct
    case indirect
}

public struct SpatialClickStateMachine: Sendable {
    public struct Configuration: Sendable, Equatable {
        public var bounceRefractoryWindow: TimeInterval
        public var doubleTapWindow: TimeInterval
        public var doubleTapSlop: CGFloat
        public var dragThreshold: CGFloat
        public var doubleTapDragHoldDelay: TimeInterval
        public var firstTapMoveThreshold: CGFloat
        public var firstTapAllowableMovement: CGFloat
        public var firstTapMaxDuration: TimeInterval

        public init(
            touchKind: SpatialTouchKind = .indirect,
            bounceRefractoryWindow: TimeInterval? = nil,
            doubleTapWindow: TimeInterval = 0.30,
            doubleTapSlop: CGFloat = 28,
            dragThreshold: CGFloat = 8,
            doubleTapDragHoldDelay: TimeInterval = 0.12,
            firstTapMoveThreshold: CGFloat? = nil,
            firstTapAllowableMovement: CGFloat = 22,
            firstTapMaxDuration: TimeInterval = 0.18
        ) {
            self.bounceRefractoryWindow = bounceRefractoryWindow ?? (touchKind == .indirect ? 0.045 : 0)
            self.doubleTapWindow = doubleTapWindow
            self.doubleTapSlop = doubleTapSlop
            self.dragThreshold = dragThreshold
            self.doubleTapDragHoldDelay = doubleTapDragHoldDelay
            self.firstTapMoveThreshold = firstTapMoveThreshold ?? (touchKind == .indirect ? 12 : 8)
            self.firstTapAllowableMovement = firstTapAllowableMovement
            self.firstTapMaxDuration = firstTapMaxDuration
        }
    }

    public enum Phase: Sendable, Equatable {
        case idle
        case trackingFirstTap(origin: CGPoint, startTime: TimeInterval)
        case moving
        case armedSecondTap(origin: CGPoint, startTime: TimeInterval, anchorTarget: CGPoint)
        case doubleTapDragging
        case suppressBounce
    }

    public enum Action: Sendable, Equatable {
        case none
        case emitTap(at: CGPoint)
        case beginMove
        case beginDrag(at: CGPoint)
        case endDrag(at: CGPoint)
    }

    private struct TapCandidate: Sendable, Equatable {
        let point: CGPoint
        let time: TimeInterval
        let target: CGPoint
    }

    public var configuration: Configuration
    public private(set) var phase: Phase = .idle
    private var lastReleaseTime: TimeInterval?
    private var pendingDoubleTap: TapCandidate?

    public init(touchKind: SpatialTouchKind = .indirect) {
        self.configuration = Configuration(touchKind: touchKind)
    }

    public init(configuration: Configuration) {
        self.configuration = configuration
    }

    public var isArmedSecondTap: Bool {
        if case .armedSecondTap = phase { return true }
        return false
    }

    public var isDoubleTapDragging: Bool {
        if case .doubleTapDragging = phase { return true }
        return false
    }

    public var isTrackingFirstTap: Bool {
        if case .trackingFirstTap = phase { return true }
        return false
    }

    public var isMoving: Bool {
        if case .moving = phase { return true }
        return false
    }

    public var isSuppressingBounce: Bool {
        if case .suppressBounce = phase { return true }
        return false
    }

    public mutating func touchBegan(
        at point: CGPoint,
        time: TimeInterval,
        anchorTarget: CGPoint? = nil,
        allowDoubleTap: Bool = true
    ) -> Action {
        if configuration.bounceRefractoryWindow > 0,
           let lastReleaseTime {
            let sinceRelease = time - lastReleaseTime
            if sinceRelease >= 0, sinceRelease < configuration.bounceRefractoryWindow {
                pendingDoubleTap = nil
                phase = .suppressBounce
                return .none
            }
        }

        if allowDoubleTap,
           let candidate = pendingDoubleTap {
            let elapsed = time - candidate.time
            let distance = hypot(point.x - candidate.point.x, point.y - candidate.point.y)
            if elapsed >= 0, elapsed <= configuration.doubleTapWindow, distance <= configuration.doubleTapSlop {
                pendingDoubleTap = nil
                phase = .armedSecondTap(
                    origin: point,
                    startTime: time,
                    anchorTarget: anchorTarget ?? candidate.target
                )
                return .none
            }
        }

        pendingDoubleTap = nil
        phase = .trackingFirstTap(origin: point, startTime: time)
        return .none
    }

    public mutating func touchMoved(to point: CGPoint, time _: TimeInterval) -> Action {
        switch phase {
        case .trackingFirstTap(let origin, _):
            if hypot(point.x - origin.x, point.y - origin.y) > configuration.firstTapMoveThreshold {
                phase = .moving
                return .beginMove
            }
            return .none
        case .armedSecondTap(let origin, _, let anchorTarget):
            if hypot(point.x - origin.x, point.y - origin.y) > configuration.dragThreshold {
                phase = .doubleTapDragging
                return .beginDrag(at: anchorTarget)
            }
            return .none
        case .idle, .moving, .doubleTapDragging, .suppressBounce:
            return .none
        }
    }

    public mutating func holdTimerExpired(at time: TimeInterval) -> Action {
        guard case .armedSecondTap(_, let startTime, let anchorTarget) = phase else {
            return .none
        }
        guard time - startTime >= configuration.doubleTapDragHoldDelay else {
            return .none
        }
        phase = .doubleTapDragging
        return .beginDrag(at: anchorTarget)
    }

    public mutating func touchEnded(
        at point: CGPoint,
        time: TimeInterval,
        tapTarget: CGPoint? = nil,
        recordDoubleTapCandidate: Bool = true
    ) -> Action {
        switch phase {
        case .trackingFirstTap(let origin, let startTime):
            phase = .idle
            let distance = hypot(point.x - origin.x, point.y - origin.y)
            let duration = time - startTime
            if distance <= configuration.firstTapAllowableMovement,
               duration >= 0,
               duration <= configuration.firstTapMaxDuration {
                let resolvedTarget = tapTarget ?? origin
                lastReleaseTime = time
                if recordDoubleTapCandidate {
                    pendingDoubleTap = TapCandidate(point: point, time: time, target: resolvedTarget)
                } else {
                    pendingDoubleTap = nil
                }
                return .emitTap(at: resolvedTarget)
            }
            return .none
        case .armedSecondTap(_, _, let anchorTarget):
            phase = .idle
            pendingDoubleTap = nil
            lastReleaseTime = time
            return .emitTap(at: tapTarget ?? anchorTarget)
        case .doubleTapDragging:
            phase = .idle
            pendingDoubleTap = nil
            lastReleaseTime = time
            return .endDrag(at: tapTarget ?? point)
        case .moving, .suppressBounce, .idle:
            phase = .idle
            return .none
        }
    }

    public mutating func touchCancelled(at point: CGPoint? = nil) -> Action {
        switch phase {
        case .doubleTapDragging:
            phase = .idle
            pendingDoubleTap = nil
            return .endDrag(at: point ?? .zero)
        case .idle, .trackingFirstTap, .moving, .armedSecondTap, .suppressBounce:
            phase = .idle
            return .none
        }
    }

    public mutating func cancelActiveFirstTap() {
        switch phase {
        case .trackingFirstTap, .moving, .armedSecondTap, .suppressBounce:
            phase = .idle
            pendingDoubleTap = nil
        case .idle, .doubleTapDragging:
            break
        }
    }

    public mutating func reset() {
        phase = .idle
        lastReleaseTime = nil
        pendingDoubleTap = nil
    }
}
