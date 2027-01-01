#if os(iOS)
import Foundation
import Observation
import Synchronization
import UIKit

// Standalone InputManager test: substitute this recording transport for WebRTCManager.swift.
struct InputEvent {
    let type: String
    let data: [String: JSONValue]
}

@Observable @MainActor
final class WebRTCManager {
    var isConnected = true
    var isConnecting = false
    var isStreamStalled = false
    private(set) var events: [InputEvent] = []

    func sendInputEvent(_ event: InputEvent) { events.append(event) }
}

private final class DelayedKeyboardPrint: URLProtocol, @unchecked Sendable {
    static let requests = Mutex<[DelayedKeyboardPrint]>([])
    let stopped = Mutex(false)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { stopped.withLock { $0 = true } }

    override func startLoading() {
        switch request.url?.path {
        case "/api/system/get_config":
            reply(#"{"ok":true,"result":{"success":true,"config":{"keymap":"de","is_absolute_mouse":true}}}"#)
        case "/api/hid/print":
            Self.requests.withLock { $0.append(self) }
        default:
            preconditionFailure("Unexpected mock device request")
        }
    }

    func reply(_ json: String = #"{"ok":true,"result":{}}"#) {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main @MainActor
struct SoftwareKeyboardInputTests {
    private static func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            precondition(ContinuousClock.now < deadline, "Timed out waiting for software keyboard input")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func body(of request: URLRequest) -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 128)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { return data }
            data.append(buffer, count: count)
        }
    }

    private static func printRequest(_ index: Int, text: String) async throws -> DelayedKeyboardPrint {
        try await eventually { DelayedKeyboardPrint.requests.withLock { $0.count > index } }
        let print = DelayedKeyboardPrint.requests.withLock { $0[index] }
        precondition(body(of: print.request) == Data(text.utf8))
        precondition(URLComponents(url: print.request.url!, resolvingAgainstBaseURL: false)?.queryItems?
            .contains(URLQueryItem(name: "keymap", value: "de")) == true)
        return print
    }

    private static func checkKeys(_ events: ArraySlice<InputEvent>, codes: [Int], down: [Bool]) {
        precondition(events.allSatisfy { $0.type == "keyboard" })
        precondition(events.map { $0.data["keyCode"] } == codes.map { .int($0) })
        precondition(events.map { $0.data["isKeyDown"] } == down.map { .bool($0) })
    }

    static func main() async throws {
        let suite = "Overlook.SoftwareKeyboardInputTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DelayedKeyboardPrint.self]
        let client = try GLKVMClient(host: "software-keyboard.invalid", allowInsecureTLS: false,
                                     configuration: config, defaults: defaults)
        let video = WebRTCManager()
        let input = InputManager()
        input.setTransportMode(.webRTC)
        input.setup(with: video)
        input.setGLKVMClient(client)
        input.setDeviceKeymap("de")
        input.startFullInputCapture()

        input.handleSoftwareText("a")
        let first = try await printRequest(0, text: "a")
        input.handleSoftwareText("b")
        input.sendSpecialKey(.keyboardDeleteOrBackspace)
        input.sendSpecialKey(.keyboardReturnOrEnter)
        precondition(!input.isTypingPassword && video.events.isEmpty)
        precondition(DelayedKeyboardPrint.requests.withLock { $0.count } == 1)
        first.reply()
        let second = try await printRequest(1, text: "b")
        precondition(video.events.isEmpty)
        second.reply()
        try await eventually { !input.isPasteInProgress }
        checkKeys(video.events[...], codes: [51, 51, 36, 36], down: [true, false, true, false])

        input.handleSoftwareText("é")
        let cancelled = try await printRequest(2, text: "é")
        input.sendSpecialKey(.keyboardTab)
        input.sendSpecialKey(.keyboardEscape)
        try await eventually { cancelled.stopped.withLock { $0 } }
        precondition(!input.isPasteInProgress && video.events.count == 4)

        input.handleSoftwareText("a")
        let captureLoss = try await printRequest(3, text: "a")
        input.handleSoftwareText("stale")
        input.sendSpecialKey(.keyboardTab)
        input.stopKeyboardCapture()
        input.startKeyboardCapture()
        input.handleSoftwareText("c", modifiers: [.control, .alternate, .command])
        input.sendSpecialKey(.keyboardTab, modifiers: .command)
        try await eventually { captureLoss.stopped.withLock { $0 } && !input.isPasteInProgress }
        precondition(DelayedKeyboardPrint.requests.withLock { $0.count } == 4)
        checkKeys(video.events.dropFirst(4), codes: [59, 58, 55, 8, 8, 55, 58, 59, 55, 48, 48, 55],
                  down: [true, true, true, true, false, false, false, false, true, true, false, false])

        let beforePassword = video.events.count
        var passwordStrokes = 0
        let password = input.startTypingPassword("secret", layout: .qwertyUS, pressReturn: true,
                                                 client: client, stillActive: { true },
                                                 dispatchKey: { _, _ in passwordStrokes += 1 })
        precondition(password != nil && input.isTypingPassword)
        input.handleSoftwareText("c", modifiers: .control)
        input.sendSpecialKey(.keyboardTab)
        input.performRemoteKeyboardAction(.insert)
        let size = CGSize(width: 100, height: 100)
        let point = CGPoint(x: 50, y: 50)
        input.handleVideoMouseMove(pointInView: point, viewSize: size, videoSize: size)
        input.handleVideoMouseButton(button: .left, isDown: true, pointInView: point, viewSize: size, videoSize: size)
        input.handleVideoMouseScroll(deltaX: 0, deltaY: 1, at: point, viewSize: size, videoSize: size)
        input.sendSpecialKey(.keyboardEscape)
        await password?.value
        precondition(!input.isTypingPassword && !input.isPasteInProgress && passwordStrokes == 0)
        precondition(video.events.count == beforePassword)
    }
}
#endif
