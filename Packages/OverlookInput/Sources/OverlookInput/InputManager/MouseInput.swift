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
        lastSentAbsolutePoint = nil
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
        // see whether it needs to start a sender. The socket runs on its own queue.
        mouseMoveSenderTask = Task(priority: .userInitiated) { @MainActor [weak self] in
            let clock = ContinuousClock()
            var nextSendDeadline = clock.now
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

                let epoch = self.connectionEpoch
                if self.transportMode == .glkvmWebSocket,
                   let ws = self.glkvmWebSocketClient,
                   self.isMouseCaptureEnabled,
                   !self.isTypingPassword {
                    if isAbsolute, let move = absoluteMove {
                        let target = SentAbsolutePoint(epoch: epoch, x: move.toX, y: move.toY)
                        if self.lastSentAbsolutePoint != target {
                            self.lastSentAbsolutePoint = target
                            self.dispatchHID(for: ws, expectedEpoch: epoch) {
                                _ = ws.enqueueHidMouseMove(toX: move.toX, toY: move.toY)
                            }
                        }
                    } else if let move = relativeMove {
                        self.dispatchHID(for: ws, expectedEpoch: epoch) {
                            Self.enqueueRelativeMouseMove(move, through: ws)
                        }
                    }
                }

                let interval = Duration.nanoseconds(Int64(self.mouseMoveSendIntervalNs))
                nextSendDeadline = max(clock.now, nextSendDeadline + interval)
                try? await clock.sleep(until: nextSendDeadline, tolerance: .microseconds(500))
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

    public func sendVideoMouseTap(
        button: MouseButton,
        pointInView: CGPoint,
        viewSize: CGSize,
        videoSize: CGSize?,
        dwellNs: UInt64 = InputManager.defaultTapPulseDurationNs
    ) {
        guard isMouseCaptureEnabled, !isTypingPassword else { return }
        let timestamp = CACurrentMediaTime()
        if isKeyboardCaptureEnabled {
            #if os(macOS)
            let flags = NSEvent.modifierFlags
            resumePasteModifiers(flags: flags, timestamp: timestamp)
            if flags.contains(.command) { flushPendingCommandKeyIfNeeded(timestamp: timestamp, modifiers: flags) }
            #elseif os(iOS) || os(visionOS)
            resumePasteModifiers(flags: hardwareModifierFlags, timestamp: timestamp)
            #endif
        }

        flushPendingMouseTapReleases()
        guard heldMouseButtons[button] == nil else { return }

        let normalized = normalizePointInViewToVideo(pointInView: pointInView, viewSize: viewSize, videoSize: videoSize)
        heldMouseButtons[button] = normalized
        updateHeldInputWatchdog()

        let epoch = connectionEpoch
        if transportMode == .glkvmWebSocket,
           let buttonName = glkvmMouseButtonName(button),
           let ws = glkvmWebSocketClient {
            let shouldMove = isGLKVMAbsoluteMouseMode && isNormalized(normalized)
            let absoluteTarget: SentAbsolutePoint?
            if shouldMove {
                pendingAbsoluteMouseMove = nil
                let (toX, toY) = glkvmAbsolutePoint(fromNormalized: normalized)
                let candidate = SentAbsolutePoint(epoch: epoch, x: toX, y: toY)
                if lastSentAbsolutePoint != candidate {
                    lastSentAbsolutePoint = candidate
                    absoluteTarget = candidate
                } else {
                    absoluteTarget = nil
                }
            } else {
                absoluteTarget = nil
            }
            let relativeMove = shouldMove ? nil : pendingRelativeMouseMove
            if !shouldMove { pendingRelativeMouseMove = nil }

            dispatchHID(for: ws, expectedEpoch: epoch) {
                if let absoluteTarget {
                    _ = ws.enqueueHidMouseMove(toX: absoluteTarget.x, toY: absoluteTarget.y)
                } else if let relativeMove {
                    Self.enqueueRelativeMouseMove(relativeMove, through: ws)
                }
                _ = ws.enqueueHidMouseButton(button: buttonName, state: true)
            }
        } else if transportMode == .webRTC {
            sendWebRTCInput(type: "mouse-button", data: [
                "button": .int(button.rawValue),
                "isDown": .bool(true),
                "x": .double(normalized.x),
                "y": .double(normalized.y),
                "timestamp": .double(timestamp),
            ])
        }

        if dwellNs == 0 {
            let noop = Task<Void, Never> {}
            pendingMouseTapReleases[button] = PendingMouseTapRelease(epoch: epoch, button: button, position: normalized, task: noop)
            completePendingMouseTapRelease(for: button, expectedEpoch: epoch)
            return
        }

        let releaseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .nanoseconds(dwellNs), tolerance: .zero, clock: .continuous)
            guard let self, !Task.isCancelled else { return }
            self.completePendingMouseTapRelease(for: button, expectedEpoch: epoch)
        }
        pendingMouseTapReleases[button] = PendingMouseTapRelease(
            epoch: epoch,
            button: button,
            position: normalized,
            task: releaseTask
        )
    }

    func cancelPendingMouseTapReleases(flush: Bool) {
        guard !pendingMouseTapReleases.isEmpty else { return }
        if flush {
            flushPendingMouseTapReleases()
            return
        }
        for pending in pendingMouseTapReleases.values {
            pending.task.cancel()
        }
        pendingMouseTapReleases.removeAll()
    }

    func flushPendingMouseTapReleases() {
        guard !pendingMouseTapReleases.isEmpty else { return }
        let pendingList = Array(pendingMouseTapReleases.values)
        pendingMouseTapReleases.removeAll()
        for pending in pendingList {
            pending.task.cancel()
            emitTapRelease(pending)
        }
    }

    private func completePendingMouseTapRelease(for button: MouseButton, expectedEpoch: UInt64) {
        guard let pending = pendingMouseTapReleases[button],
              pending.epoch == expectedEpoch else { return }
        pendingMouseTapReleases.removeValue(forKey: button)
        emitTapRelease(pending)
    }

    private func emitTapRelease(_ pending: PendingMouseTapRelease) {
        guard pending.epoch == connectionEpoch else { return }
        guard heldMouseButtons.removeValue(forKey: pending.button) != nil else { return }
        updateHeldInputWatchdog()

        if transportMode == .glkvmWebSocket,
           let buttonName = glkvmMouseButtonName(pending.button),
           let ws = glkvmWebSocketClient {
            let epoch = pending.epoch
            dispatchHID(for: ws, expectedEpoch: epoch) {
                _ = ws.enqueueHidMouseButton(button: buttonName, state: false)
            }
        } else if transportMode == .webRTC {
            sendWebRTCInput(type: "mouse-button", data: [
                "button": .int(pending.button.rawValue),
                "isDown": .bool(false),
                "x": .double(pending.position.x),
                "y": .double(pending.position.y),
                "timestamp": .double(CACurrentMediaTime()),
            ])
        }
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
                flushPendingMouseTapReleases()
                if heldMouseButtons[event.button] != nil {
                    return
                }
                heldMouseButtons[event.button] = event.position
                updateHeldInputWatchdog()
            } else {
                if let pending = pendingMouseTapReleases[event.button] {
                    pendingMouseTapReleases.removeValue(forKey: event.button)
                    pending.task.cancel()
                    emitTapRelease(pending)
                    return
                }
                guard heldMouseButtons.removeValue(forKey: event.button) != nil else {
                    return
                }
                updateHeldInputWatchdog()
            }
        }

        if transportMode == .glkvmWebSocket,
           let button = glkvmMouseButtonName(event.button),
           let ws = glkvmWebSocketClient {
            let epoch = connectionEpoch
            let shouldMove = !isTypingPassword && isGLKVMAbsoluteMouseMode && isNormalized(event.position)
            let absolutePoint = shouldMove ? glkvmAbsolutePoint(fromNormalized: event.position) : nil
            // A button's position supersedes queued hover motion. Relative deltas
            // must instead be sent on the same side of the press/release as received.
            if shouldMove {
                pendingAbsoluteMouseMove = nil
                if let absolutePoint {
                    lastSentAbsolutePoint = SentAbsolutePoint(epoch: epoch, x: absolutePoint.0, y: absolutePoint.1)
                }
            }
            let relativeMove = pendingRelativeMouseMove
            pendingRelativeMouseMove = nil
            dispatchHID(for: ws, expectedEpoch: epoch) {
                if let absolutePoint {
                    _ = ws.enqueueHidMouseMove(toX: absolutePoint.0, toY: absolutePoint.1)
                } else if let relativeMove {
                    Self.enqueueRelativeMouseMove(relativeMove, through: ws)
                }
                _ = ws.enqueueHidMouseButton(button: button, state: event.isDown)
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
        let epoch = connectionEpoch
        if transportMode == .glkvmWebSocket, isGLKVMAbsoluteMouseMode, isNormalized(event.position), let ws = glkvmWebSocketClient {
            let (toX, toY) = glkvmAbsolutePoint(fromNormalized: event.position)
            let target = SentAbsolutePoint(epoch: epoch, x: toX, y: toY)
            guard lastSentAbsolutePoint != target else { return }
            lastSentAbsolutePoint = target
            dispatchHID(for: ws, expectedEpoch: epoch) {
                _ = ws.enqueueHidMouseMove(toX: toX, toY: toY)
            }
            return
        }

        if transportMode == .glkvmWebSocket, !isGLKVMAbsoluteMouseMode, let ws = glkvmWebSocketClient {
            let move = PendingRelativeMouseMove(
                deltaX: Int(event.delta.width.rounded()),
                deltaY: Int(event.delta.height.rounded())
            )
            guard move.deltaX != 0 || move.deltaY != 0 else { return }
            dispatchHID(for: ws, expectedEpoch: epoch) {
                Self.enqueueRelativeMouseMove(move, through: ws)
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
            let epoch = connectionEpoch
            let point = position.flatMap { isGLKVMAbsoluteMouseMode && isNormalized($0) ? glkvmAbsolutePoint(fromNormalized: $0) : nil }
            dispatchHID(for: ws, expectedEpoch: epoch) { [weak self] in
                guard let self, !self.isTypingPassword, self.glkvmWebSocketClient === ws else { return }
                if let point {
                    let target = SentAbsolutePoint(epoch: epoch, x: point.0, y: point.1)
                    if self.lastSentAbsolutePoint != target {
                        self.lastSentAbsolutePoint = target
                        guard ws.enqueueHidMouseMove(toX: point.0, toY: point.1) else { return }
                    }
                }
                _ = ws.enqueueHidMouseWheel(deltaX: dx, deltaY: dy)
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

    private static func enqueueRelativeMouseMove(_ move: PendingRelativeMouseMove, through ws: GLKVMClient.WebSocketClient) {
        var remainingX = move.deltaX
        var remainingY = move.deltaY

        while remainingX != 0 || remainingY != 0 {
            let dx = clampInt(remainingX, min: -127, max: 127)
            let dy = clampInt(remainingY, min: -127, max: 127)
            _ = ws.enqueueHidMouseRelative(deltaX: dx, deltaY: dy)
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
