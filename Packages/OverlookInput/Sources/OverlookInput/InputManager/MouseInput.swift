import CoreGraphics
import Foundation
import OverlookDevice
import OverlookFoundation
import QuartzCore
import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS)
import UIKit
#endif

struct MouseButtonEvent {
    let button: MouseButton
    let isDown: Bool
    let position: CGPoint
    let timestamp: CFTimeInterval
}

struct MouseMoveEvent {
    let position: CGPoint
    let delta: CGSize
    let timestamp: CFTimeInterval
}

struct MouseScrollEvent {
    let deltaX: CGFloat
    let deltaY: CGFloat
    let timestamp: CFTimeInterval
}

public enum MouseButton: Int, Codable, Sendable {
    case left = 0
    case right = 1
    case middle = 2
}

extension InputManager {
    public func setGLKVMAbsoluteMouseMode(_ isAbsolute: Bool) {
        guard isGLKVMAbsoluteMouseMode != isAbsolute else { return }
        isGLKVMAbsoluteMouseMode = isAbsolute
        pendingAbsoluteMouseMove = nil
        pendingRelativeMouseMove = nil
    }

    public func setMouseMoveRate(lowPower: Bool) {
        mouseMoveSendIntervalNs = lowPower ? Self.lowPowerMouseMoveSendIntervalNs : Self.highMouseMoveSendIntervalNs
    }

    public func startMouseCapture() {
        guard !isViewOnly, !usesExclusiveKeyboard || hasExclusiveControl else { return }
        isMouseCaptureEnabled = true
    }

    public func stopMouseCapture() {
        isMouseCaptureEnabled = false
        releaseHeldInput()
        #if os(macOS)
        if let monitor = mouseEventMonitor {
            NSEvent.removeMonitor(monitor)
            mouseEventMonitor = nil
        }
        #endif
    }

    public func handleVideoMouseMove(pointInView: CGPoint, deltaInView: CGSize = .zero, viewSize: CGSize, videoSize: CGSize?) {
        guard isMouseCaptureEnabled, !isTypingPassword else { return }
        let normalized = normalizePointInViewToVideo(pointInView: pointInView, viewSize: viewSize, videoSize: videoSize)
        let moveEvent = MouseMoveEvent(position: normalized, delta: deltaInView, timestamp: CACurrentMediaTime())
        if transportMode == .glkvmWebSocket {
            if isGLKVMAbsoluteMouseMode {
                enqueueAbsoluteMouseMoveEvent(moveEvent)
            } else {
                enqueueRelativeMouseMoveEvent(moveEvent)
            }
        } else {
            sendMouseMoveEvent(moveEvent)
        }
    }

    private func enqueueAbsoluteMouseMoveEvent(_ event: MouseMoveEvent) {
        guard isNormalized(event.position) else { return }
        let (toX, toY) = glkvmAbsolutePoint(fromNormalized: event.position)
        pendingAbsoluteMouseMove = PendingAbsoluteMouseMove(toX: toX, toY: toY)
        if mouseMoveSenderTask == nil {
            startMouseMoveSender()
        }
    }

    private func enqueueRelativeMouseMoveEvent(_ event: MouseMoveEvent) {
        let deltaX = Int(event.delta.width.rounded())
        let deltaY = Int(event.delta.height.rounded())
        guard deltaX != 0 || deltaY != 0 else { return }

        if var pending = pendingRelativeMouseMove {
            pending.deltaX += deltaX
            pending.deltaY += deltaY
            pendingRelativeMouseMove = pending
        } else {
            pendingRelativeMouseMove = PendingRelativeMouseMove(deltaX: deltaX, deltaY: deltaY)
        }

        if mouseMoveSenderTask == nil {
            startMouseMoveSender()
        }
    }

    private func startMouseMoveSender() {
        guard mouseMoveSenderTask == nil else { return }

        // Dequeue and go idle in one main-actor turn. A new move can then always
        // see whether it needs to start a sender. The socket runs on its own actor.
        mouseMoveSenderTask = Task(priority: .userInitiated) { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }

                let absoluteMove = self.pendingAbsoluteMouseMove
                let relativeMove = self.pendingRelativeMouseMove
                self.pendingAbsoluteMouseMove = nil
                self.pendingRelativeMouseMove = nil
                let isAbsolute = self.isGLKVMAbsoluteMouseMode
                guard isAbsolute ? absoluteMove != nil : relativeMove != nil else {
                    self.mouseMoveSenderTask = nil
                    return
                }

                if self.transportMode == .glkvmWebSocket, let ws = self.glkvmWebSocketClient {
                    await self.enqueueHIDTransition { [weak self] in
                        guard let self, self.glkvmWebSocketClient === ws, self.isMouseCaptureEnabled,
                              !self.isTypingPassword, self.isGLKVMAbsoluteMouseMode == isAbsolute else { return }
                        if isAbsolute, let move = absoluteMove {
                            try? await ws.sendHidMouseMove(toX: move.toX, toY: move.toY)
                        } else if let move = relativeMove {
                            await Self.sendRelativeMouseMove(move, through: ws)
                        }
                    }.value
                }

                try? await Task.sleep(nanoseconds: self.mouseMoveSendIntervalNs)
            }
        }
    }

    func stopMouseMoveSender() {
        pendingAbsoluteMouseMove = nil
        pendingRelativeMouseMove = nil
        mouseMoveSenderTask?.cancel()
        mouseMoveSenderTask = nil
    }

    public func handleVideoMouseButton(button: MouseButton, isDown: Bool, pointInView: CGPoint, viewSize: CGSize, videoSize: CGSize?) {
        guard isMouseCaptureEnabled else { return }
        let normalized = normalizePointInViewToVideo(pointInView: pointInView, viewSize: viewSize, videoSize: videoSize)
        let buttonEvent = MouseButtonEvent(button: button, isDown: isDown, position: normalized, timestamp: CACurrentMediaTime())
        sendMouseButtonEvent(buttonEvent)
    }

    public func handleVideoMouseScroll(deltaX: CGFloat, deltaY: CGFloat, at pointInView: CGPoint? = nil,
                                       viewSize: CGSize = .zero, videoSize: CGSize? = nil) {
        guard isMouseCaptureEnabled, !isTypingPassword else { return }
        let position = pointInView.map {
            normalizePointInViewToVideo(pointInView: $0, viewSize: viewSize, videoSize: videoSize)
        }
        let scrollEvent = MouseScrollEvent(deltaX: deltaX, deltaY: deltaY, timestamp: CACurrentMediaTime())
        sendMouseScrollEvent(scrollEvent, at: position)
    }

    #if os(macOS)
    public func handleMacMouseScroll(deltaX: CGFloat, deltaY: CGFloat, isDirectionInvertedFromDevice: Bool,
                                     timestamp: TimeInterval = CACurrentMediaTime()) {
        guard isMouseCaptureEnabled else { return }
        // AppKit already applies the system preference to both axes. Flip only if an override disagrees.
        let invert = naturalScrollingOverride.map { $0 != isDirectionInvertedFromDevice } ?? false
        sendMouseScrollEvent(MouseScrollEvent(deltaX: invert ? -deltaX : deltaX,
                                              deltaY: invert ? -deltaY : deltaY, timestamp: timestamp))
    }
    #endif

    #if os(macOS)
    private func handleMouseEvent(_ event: NSEvent) {
        guard isMouseCaptureEnabled else { return }

        switch event.type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp:
            let mouseEvent = MouseButtonEvent(
                button: event.type == .leftMouseDown || event.type == .leftMouseUp ? .left : .right,
                isDown: event.type == .leftMouseDown || event.type == .rightMouseDown,
                position: CGPoint(x: event.locationInWindow.x, y: event.locationInWindow.y),
                timestamp: event.timestamp
            )
            sendMouseButtonEvent(mouseEvent)

        case .mouseMoved:
            let mouseEvent = MouseMoveEvent(
                position: CGPoint(x: event.locationInWindow.x, y: event.locationInWindow.y),
                delta: CGSize(width: event.deltaX, height: -event.deltaY),
                timestamp: event.timestamp
            )
            sendMouseMoveEvent(mouseEvent)

        case .scrollWheel:
            handleMacMouseScroll(deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY,
                                 isDirectionInvertedFromDevice: event.isDirectionInvertedFromDevice,
                                 timestamp: event.timestamp)

        default:
            break
        }
    }

    private func shouldCaptureMouseEvent(_ event: NSEvent) -> Bool {
        // Filter out mouse events that should remain local
        // This is a basic implementation - you might want to add more sophisticated filtering
        return true
    }
    #endif

    public func sendClick(at location: CGPoint, in geometry: GeometryProxy, videoSize: CGSize? = nil) {
        let normalizedPosition = normalizePointInViewToVideo(
            pointInView: location,
            viewSize: geometry.size,
            videoSize: videoSize
        )

        let clickEvent = MouseButtonEvent(
            button: .left,
            isDown: true,
            position: normalizedPosition,
            timestamp: CACurrentMediaTime()
        )

        sendMouseButtonEvent(clickEvent)

        // Send release event after a short delay
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            let releaseEvent = MouseButtonEvent(
                button: .left,
                isDown: false,
                position: normalizedPosition,
                timestamp: CACurrentMediaTime()
            )
            self.sendMouseButtonEvent(releaseEvent)
        }
    }

    func sendMouseButtonEvent(_ event: MouseButtonEvent, tracked: Bool = true) {
        guard !isTypingPassword || !event.isDown else { return }
        if tracked, event.isDown, isKeyboardCaptureEnabled {
            #if os(macOS)
            let flags = NSEvent.modifierFlags
            resumePasteModifiers(flags: flags, timestamp: event.timestamp)
            if flags.contains(.command) { flushPendingCommandKeyIfNeeded(timestamp: event.timestamp, modifiers: flags) }
            #elseif os(iOS) || os(visionOS)
            resumePasteModifiers(flags: hardwareModifierFlags, timestamp: event.timestamp)
            #endif
        }
        if tracked {
            if event.isDown {
                heldMouseButtons[event.button] = event.position
            } else if heldMouseButtons.removeValue(forKey: event.button) == nil {
                return
            }
        }

        if transportMode == .glkvmWebSocket,
           let button = glkvmMouseButtonName(event.button),
           let ws = glkvmWebSocketClient {
            let shouldMove = !isTypingPassword && isGLKVMAbsoluteMouseMode && isNormalized(event.position)
            let absolutePoint = shouldMove ? glkvmAbsolutePoint(fromNormalized: event.position) : nil
            // A button's position supersedes queued hover motion. Relative deltas
            // must instead be sent on the same side of the press/release as received.
            if shouldMove { pendingAbsoluteMouseMove = nil }
            let relativeMove = pendingRelativeMouseMove
            pendingRelativeMouseMove = nil
            enqueueHIDTransition {
                if let absolutePoint {
                    try? await ws.sendHidMouseMove(toX: absolutePoint.0, toY: absolutePoint.1)
                } else if let relativeMove {
                    await Self.sendRelativeMouseMove(relativeMove, through: ws)
                }
                try? await ws.sendHidMouseButton(button: button, state: event.isDown)
            }
            return
        }

        sendWebRTCInput(type: "mouse-button", data: [
            "button": .int(event.button.rawValue),
            "isDown": .bool(event.isDown),
            "x": .double(event.position.x),
            "y": .double(event.position.y),
            "timestamp": .double(event.timestamp),
        ])
    }

    private func sendMouseMoveEvent(_ event: MouseMoveEvent) {
        guard !isTypingPassword else { return }
        if transportMode == .glkvmWebSocket, isGLKVMAbsoluteMouseMode, isNormalized(event.position), let ws = glkvmWebSocketClient {
            let (toX, toY) = glkvmAbsolutePoint(fromNormalized: event.position)
            Task { [weak self] in
                guard self?.isTypingPassword == false else { return }
                try? await ws.sendHidMouseMove(toX: toX, toY: toY)
            }
            return
        }

        if transportMode == .glkvmWebSocket, !isGLKVMAbsoluteMouseMode, let ws = glkvmWebSocketClient {
            let move = PendingRelativeMouseMove(
                deltaX: Int(event.delta.width.rounded()),
                deltaY: Int(event.delta.height.rounded())
            )
            guard move.deltaX != 0 || move.deltaY != 0 else { return }
            Task { [weak self] in
                guard self?.isTypingPassword == false else { return }
                await Self.sendRelativeMouseMove(move, through: ws)
            }
            return
        }

        sendWebRTCInput(type: "mouse-move", data: [
            "x": .double(event.position.x),
            "y": .double(event.position.y),
            "timestamp": .double(event.timestamp),
        ])
    }

    private func sendMouseScrollEvent(_ event: MouseScrollEvent, at position: CGPoint? = nil) {
        guard !isTypingPassword else { return }
        if transportMode == .glkvmWebSocket, let ws = glkvmWebSocketClient {
            let dx = Self.clampInt(Int(event.deltaX.rounded()), min: -127, max: 127)
            let dy = Self.clampInt(Int(event.deltaY.rounded()), min: -127, max: 127)
            guard dx != 0 || dy != 0 else { return }
            let point = position.flatMap { isGLKVMAbsoluteMouseMode && isNormalized($0) ? glkvmAbsolutePoint(fromNormalized: $0) : nil }
            enqueueHIDTransition { [weak self] in
                guard let self, !self.isTypingPassword, self.glkvmWebSocketClient === ws else { return }
                if let point {
                    guard (try? await ws.sendHidMouseMove(toX: point.0, toY: point.1)) != nil else { return }
                }
                guard !self.isTypingPassword, self.glkvmWebSocketClient === ws else { return }
                try? await ws.sendHidMouseWheel(deltaX: dx, deltaY: dy)
            }
            return
        }

        if let position, isNormalized(position) {
            sendMouseMoveEvent(MouseMoveEvent(position: position, delta: .zero, timestamp: event.timestamp))
        }
        sendWebRTCInput(type: "mouse-scroll", data: [
            "deltaX": .double(event.deltaX),
            "deltaY": .double(event.deltaY),
            "timestamp": .double(event.timestamp),
        ])
    }

    private func isNormalized(_ point: CGPoint) -> Bool {
        point.x >= 0 && point.x <= 1 && point.y >= 0 && point.y <= 1
    }

    private func glkvmAbsolutePoint(fromNormalized point: CGPoint) -> (Int, Int) {
        let clampedX = max(0, min(1, point.x))
        let clampedY = max(0, min(1, point.y))
        let maxAxis = 32767.0

        let signedX = (clampedX * 2.0 - 1.0) * maxAxis
        let signedY = (clampedY * 2.0 - 1.0) * maxAxis

        return (Int(signedX.rounded()), Int(signedY.rounded()))
    }

    public nonisolated static func videoContentRect(viewSize: CGSize, videoSize: CGSize?) -> CGRect {
        guard viewSize.width > 0, viewSize.height > 0,
              let videoSize, videoSize.width > 0, videoSize.height > 0 else {
            return CGRect(origin: .zero, size: viewSize)
        }

        let viewAspect = viewSize.width / viewSize.height
        let videoAspect = videoSize.width / videoSize.height

        if viewAspect > videoAspect {
            let contentWidth = viewSize.height * videoAspect
            let xOffset = (viewSize.width - contentWidth) / 2.0
            return CGRect(x: xOffset, y: 0, width: contentWidth, height: viewSize.height)
        } else {
            let contentHeight = viewSize.width / videoAspect
            let yOffset = (viewSize.height - contentHeight) / 2.0
            return CGRect(x: 0, y: yOffset, width: viewSize.width, height: contentHeight)
        }
    }

    public nonisolated static func normalizePointInViewToVideo(pointInView: CGPoint, viewSize: CGSize, videoSize: CGSize?) -> CGPoint {
        guard viewSize.width > 0, viewSize.height > 0 else {
            return .zero
        }

        let contentRect = videoContentRect(viewSize: viewSize, videoSize: videoSize)

        let clampedX = max(contentRect.minX, min(contentRect.maxX, pointInView.x))
        let clampedY = max(contentRect.minY, min(contentRect.maxY, pointInView.y))

        let normalizedX = (clampedX - contentRect.minX) / contentRect.width
        let normalizedY = (clampedY - contentRect.minY) / contentRect.height

        return CGPoint(x: max(0, min(1, normalizedX)), y: max(0, min(1, normalizedY)))
    }

    public func normalizePointInViewToVideo(pointInView: CGPoint, viewSize: CGSize, videoSize: CGSize?) -> CGPoint {
        Self.normalizePointInViewToVideo(pointInView: pointInView, viewSize: viewSize, videoSize: videoSize)
    }

    func glkvmMouseButtonName(_ button: MouseButton) -> String? {
        switch button {
        case .left:
            return "left"
        case .right:
            return "right"
        case .middle:
            return "middle"
        }
    }

    private static func sendRelativeMouseMove(_ move: PendingRelativeMouseMove, through ws: GLKVMClient.WebSocketClient) async {
        var remainingX = move.deltaX
        var remainingY = move.deltaY

        while !Task.isCancelled, remainingX != 0 || remainingY != 0 {
            let dx = clampInt(remainingX, min: -127, max: 127)
            let dy = clampInt(remainingY, min: -127, max: 127)
            try? await ws.sendHidMouseRelative(deltaX: dx, deltaY: dy)
            remainingX -= dx
            remainingY -= dy
        }
    }

    private static func clampInt(_ value: Int, min: Int, max: Int) -> Int {
        if value < min { return min }
        if value > max { return max }
        return value
    }
}
