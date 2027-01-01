import CoreGraphics

struct PinchAnchor {
    private static let tolerance: CGFloat = 8
    let origin: CGPoint
    let target: CGPoint
    private(set) var isDragging = false

    init(origin: CGPoint, cursor: CGPoint?) {
        self.origin = origin
        if let cursor, hypot(origin.x - cursor.x, origin.y - cursor.y) <= Self.tolerance {
            target = cursor
        } else {
            target = origin
        }
    }

    mutating func allowsDrag(to point: CGPoint) -> Bool {
        // Measure from the hand's starting point, even when the click snapped to the cursor.
        if hypot(point.x - origin.x, point.y - origin.y) > Self.tolerance {
            isDragging = true
        }
        return isDragging
    }
}
