#if os(iOS) || os(visionOS)
import Foundation
import OverlookDevice
import OverlookFoundation
import OverlookInput
import Synchronization
import Testing
import UIKit

private final class DelayedKeyboardPrint: URLProtocol {
    private static let requestsLock = NSLock()
    nonisolated(unsafe) private static var storage: [DelayedKeyboardPrint] = []
    let stopped = Mutex(false)

    static var requestCount: Int {
        requestsLock.withLock { storage.count }
    }

    static func request(at index: Int) -> DelayedKeyboardPrint {
        requestsLock.withLock { storage[index] }
    }

    static func resetRequests() {
        requestsLock.withLock { storage.removeAll() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { stopped.withLock { $0 = true } }

    override func startLoading() {
        switch request.url?.path {
        case "/api/system/get_config":
            reply(#"{"ok":true,"result":{"success":true,"config":{"keymap":"de","is_absolute_mouse":true}}}"#)
        case "/api/hid/print":
            Self.requestsLock.withLock { Self.storage.append(self) }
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

@Suite(.serialized)
struct SoftwareKeyboardInputTests {
    @MainActor
    private static func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() {
            #expect(ContinuousClock.now < deadline, "Timed out waiting for software keyboard input")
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

    @MainActor
    private static func printRequest(_ index: Int, text: String) async throws -> DelayedKeyboardPrint {
        try await eventually { DelayedKeyboardPrint.requestCount > index }
        let print = DelayedKeyboardPrint.request(at: index)
        #expect(body(of: print.request) == Data(text.utf8))
        #expect(URLComponents(url: print.request.url!, resolvingAgainstBaseURL: false)?.queryItems?
            .contains(URLQueryItem(name: "keymap", value: "de")) == true)
        return print
    }

    private static func checkKeys(_ events: ArraySlice<InputEvent>, codes: [Int], down: [Bool]) {
        #expect(events.allSatisfy { $0.type == "keyboard" })
        #expect(events.map { $0.data["keyCode"] } == codes.map { .int($0) })
        #expect(events.map { $0.data["isKeyDown"] } == down.map { .bool($0) })
    }

    @MainActor
    @Test func pasteUsesTextFromTheUserActionAndHonorsViewOnly() async throws {
        DelayedKeyboardPrint.resetRequests()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DelayedKeyboardPrint.self]
        let client = try GLKVMClient(host: "paste.invalid", allowInsecureTLS: false, configuration: config)
        let video = RecordingInputTransport()
        let input = InputManager()
        input.setTransportMode(.webRTC)
        input.setup(with: video)
        input.setGLKVMClient(client)
        input.setDeviceKeymap("de")

        var text = "  first\r\nline  "
        input.typeClipboard(to: client) { text }
        text = "changed"
        let request = try await Self.printRequest(0, text: "first\nline")
        request.reply()
        try await Self.eventually { !input.isPasteInProgress }

        input.setViewOnly(true)
        input.typeClipboard(to: client) {
            Issue.record("View Only should not read the clipboard")
            return nil
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func softwareKeyboardQueueCancellationAndPasswordGuard() async throws {
        DelayedKeyboardPrint.resetRequests()
        let suite = "Overlook.SoftwareKeyboardInputTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DelayedKeyboardPrint.self]
        let client = try GLKVMClient(host: "software-keyboard.invalid", allowInsecureTLS: false,
                                     configuration: config, defaults: defaults)
        let video = RecordingInputTransport()
        let input = InputManager()
        input.setTransportMode(.webRTC)
        input.setup(with: video)
        input.setGLKVMClient(client)
        input.setDeviceKeymap("de")
        input.startFullInputCapture()

        input.handleSoftwareText("a")
        let first = try await Self.printRequest(0, text: "a")
        input.handleSoftwareText("b")
        input.sendSpecialKey(.keyboardDeleteOrBackspace)
        input.sendSpecialKey(.keyboardReturnOrEnter)
        #expect(!input.isTypingPassword && video.events.isEmpty)
        #expect(DelayedKeyboardPrint.requestCount == 1)
        first.reply()
        let second = try await Self.printRequest(1, text: "b")
        #expect(video.events.isEmpty)
        second.reply()
        try await Self.eventually { !input.isPasteInProgress }
        Self.checkKeys(video.events[...], codes: [51, 51, 36, 36], down: [true, false, true, false])

        input.handleSoftwareText("é")
        let cancelled = try await Self.printRequest(2, text: "é")
        input.sendSpecialKey(.keyboardTab)
        input.sendSpecialKey(.keyboardEscape)
        try await Self.eventually { cancelled.stopped.withLock { $0 } }
        #expect(!input.isPasteInProgress && video.events.count == 4)

        input.handleSoftwareText("a")
        let captureLoss = try await Self.printRequest(3, text: "a")
        input.handleSoftwareText("stale")
        input.sendSpecialKey(.keyboardTab)
        input.stopKeyboardCapture()
        input.startKeyboardCapture()
        input.handleSoftwareText("c", modifiers: [.control, .alternate, .command])
        input.sendSpecialKey(.keyboardTab, modifiers: .command)
        try await Self.eventually { captureLoss.stopped.withLock { $0 } && !input.isPasteInProgress }
        #expect(DelayedKeyboardPrint.requestCount == 4)
        Self.checkKeys(video.events.dropFirst(4), codes: [59, 58, 55, 8, 8, 55, 58, 59, 55, 48, 48, 55],
                       down: [true, true, true, true, false, false, false, false, true, true, false, false])

        let beforePassword = video.events.count
        var passwordStrokes = 0
        let password = input.startTypingPassword("secret", layout: .qwertyUS, pressReturn: true,
                                                 client: client, stillActive: { true },
                                                 dispatchKey: { _, _ in passwordStrokes += 1 })
        #expect(password != nil && input.isTypingPassword)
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
        #expect(!input.isTypingPassword && !input.isPasteInProgress && passwordStrokes == 0)
        #expect(video.events.count == beforePassword)
    }
}
#endif
