import Foundation
import Network
import OverlookDevice
import OverlookFoundation
@testable import OverlookInput
import Testing

#if os(macOS)
import AppKit
import Carbon
#elseif os(iOS) || os(visionOS)
import UIKit
#endif

private final class ShortcutLoopbackServer: @unchecked Sendable {
    struct FrameRecord: Sendable {
        let data: Data
        let receivedNs: UInt64
    }

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var connections: [ObjectIdentifier: NWConnection] = [:]
        var opened = false
        var openedWaiters: [CheckedContinuation<Void, Never>] = []
        var frames: [FrameRecord] = []
        var frameWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.remote.shortcut.loopback", qos: .userInteractive)
    private let state = State()

    var port: UInt16? { listener.port?.rawValue }

    init?() async {
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        wsOptions.setClientRequestHandler(queue) { _, _ in
            NWProtocolWebSocket.Response(status: .accept, subprotocol: nil, additionalHeaders: nil)
        }
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcpOptions)
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        params.allowLocalEndpointReuse = true

        guard let listener = try? NWListener(using: params, on: .any) else {
            return nil
        }
        self.listener = listener

        let ready = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            final class Once: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                func resume(_ cont: CheckedContinuation<Bool, Never>, _ value: Bool) {
                    let shouldResume = lock.withLock { () -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume { cont.resume(returning: value) }
                }
            }
            let once = Once()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once.resume(continuation, true)
                case .failed, .cancelled: once.resume(continuation, false)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] conn in
                self?.accept(conn)
            }
            listener.start(queue: self.queue)
        }
        guard ready else {
            listener.cancel()
            return nil
        }
    }

    private func accept(_ conn: NWConnection) {
        let key = ObjectIdentifier(conn)
        state.lock.withLock {
            state.connections[key] = conn
        }
        conn.stateUpdateHandler = { [weak self] connState in
            guard let self else { return }
            switch connState {
            case .ready:
                let waiters = self.state.lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                    self.state.opened = true
                    let w = self.state.openedWaiters
                    self.state.openedWaiters.removeAll()
                    return w
                }
                waiters.forEach { $0.resume() }
                self.receiveNext(on: conn, key: key)
            case .failed, .cancelled:
                _ = self.state.lock.withLock {
                    self.state.connections.removeValue(forKey: key)
                }
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func receiveNext(on conn: NWConnection, key: ObjectIdentifier) {
        conn.receiveMessage { [weak self] data, context, isComplete, error in
            guard let self else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            if let meta {
                switch meta.opcode {
                case .binary:
                    if let data, !data.isEmpty {
                        self.recordFrame(FrameRecord(data: data, receivedNs: now))
                    }
                case .close:
                    conn.cancel()
                    _ = self.state.lock.withLock { self.state.connections.removeValue(forKey: key) }
                    return
                default:
                    break
                }
            }
            if error != nil || (isComplete && meta == nil && (data?.isEmpty ?? true)) {
                conn.cancel()
                _ = self.state.lock.withLock { self.state.connections.removeValue(forKey: key) }
                return
            }
            self.receiveNext(on: conn, key: key)
        }
    }

    private func recordFrame(_ record: FrameRecord) {
        let waiters = state.lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            state.frames.append(record)
            let w = state.frameWaiters
            state.frameWaiters.removeAll()
            return w
        }
        waiters.forEach { $0.resume() }
    }

    func waitUntilOpened() async {
        await withCheckedContinuation { continuation in
            state.lock.withLock {
                if state.opened {
                    continuation.resume()
                } else {
                    state.openedWaiters.append(continuation)
                }
            }
        }
    }

    func waitForFrames(before marker: Data) async -> [FrameRecord] {
        while true {
            let current = state.lock.withLock { state.frames }
            if let index = current.firstIndex(where: { $0.data == marker }) {
                return Array(current[..<index])
            }
            await withCheckedContinuation { continuation in
                state.lock.withLock {
                    if state.frames.contains(where: { $0.data == marker }) {
                        continuation.resume()
                    } else {
                        state.frameWaiters.append(continuation)
                    }
                }
            }
        }
    }

    func clearFrames() {
        state.lock.withLock { state.frames.removeAll() }
    }

    func stop() {
        listener.cancel()
        let conns = state.lock.withLock { () -> [NWConnection] in
            let all = Array(state.connections.values)
            state.connections.removeAll()
            return all
        }
        conns.forEach { $0.cancel() }
    }
}

private func frameKey(_ name: String, down: Bool) -> Data {
    Data([0x01, down ? 0x01 : 0x00]) + Data(name.utf8)
}

private final class StubConfigURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var responders: [String: (URLRequest) -> (Int, String)] = [:]

    static func setResponder(for host: String, responder: @escaping (URLRequest) -> (Int, String)) {
        lock.withLock { responders[host] = responder }
    }

    static func reset() {
        lock.withLock { responders.removeAll() }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let host = request.url?.host ?? ""
        let responder = Self.lock.withLock { Self.responders[host] }
        let (status, json) = responder?(request) ?? (404, #"{"ok":false}"#)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized)
struct RemoteShortcutDispatchTests {
    @MainActor
    private func makeConnectedWSInput(server: ShortcutLoopbackServer) async throws -> (InputManager, GLKVMClient.WebSocketClient, RecordingInputTransport) {
        let port = try #require(server.port)
        let ws = GLKVMClient.WebSocketClient(
            session: URLSession(configuration: .default),
            request: URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/api/ws?stream=1&events=0")!)
        )
        await ws.connect()
        await server.waitUntilOpened()
        let transport = RecordingInputTransport()
        let input = InputManager()
        input.setup(with: transport)
        input.glkvmWebSocketClient = ws
        return (input, ws, transport)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func canSendKeyChordTransportAndStateGating() async throws {
        let server = try #require(await ShortcutLoopbackServer())
        defer { server.stop() }
        let (input, _, transport) = try await makeConnectedWSInput(server: server)
        defer {
            input.disconnectGLKVMWebSocket()
            _ = transport
        }

        // Invalid / empty chords are rejected
        #expect(!input.canSendKeyChord([]))
        #expect(!input.canSendKeyChord([""]))
        #expect(!input.canSendKeyChord(["   "]))
        #expect(!input.canSendKeyChord(["ControlLeft", " "]))

        // WebSocket transport supports all GLKVM HID keys including missing Mac keys
        #expect(input.canSendKeyChord(["Escape"]))
        #expect(input.canSendKeyChord(["ControlLeft", "AltLeft", "Delete"]))
        #expect(input.canSendKeyChord(["Insert"]))
        #expect(input.canSendKeyChord(["PrintScreen"]))
        #expect(input.canSendKeyChord(["ScrollLock"]))
        #expect(input.canSendKeyChord(["Pause"]))
        #expect(input.canSendKeyChord(["ContextMenu"]))

        // View-only and transport states gate canSendKeyChord
        input.setViewOnly(true)
        #expect(!input.canSendKeyChord(["Escape"]))
        input.setViewOnly(false)
        #expect(input.canSendKeyChord(["Escape"]))

        transport.isStreamStalled = true
        #expect(!input.canSendKeyChord(["Escape"]))
        transport.isStreamStalled = false

        transport.isConnecting = true
        #expect(!input.canSendKeyChord(["Escape"]))
        transport.isConnecting = false

        transport.isConnected = false
        #expect(!input.canSendKeyChord(["Escape"]))
        transport.isConnected = true

        // Password typing blocks chord dispatch
        let suite = "Overlook.ShortcutGate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = try GLKVMClient(host: "shortcut-gate.invalid", allowInsecureTLS: false, defaults: defaults)
        input.glkvmClient = client
        let passwordTask = input.startTypingPassword(
            "a", layout: .qwertyUS, pressReturn: false, client: client,
            stillActive: { true }, dispatchKey: { _, _ in try await Task.sleep(for: .milliseconds(200)) }
        )
        #expect(input.isTypingPassword)
        #expect(!input.canSendKeyChord(["Escape"]))
        input.cancelPaste()
        await passwordTask?.value
        #expect(!input.isTypingPassword)
        #expect(input.canSendKeyChord(["Escape"]))

        // WebRTC transport supports mapped Mac keys and rejects unmapped GLKVM-only keys
        input.setTransportMode(.webRTC)
        #expect(input.canSendKeyChord(["Escape"]))
        #expect(input.canSendKeyChord(["ControlLeft", "AltLeft", "Delete"]))
        #expect(input.canSendKeyChord(["MetaLeft", "KeyL"]))
        #expect(input.canSendKeyChord(["F12"]))
        #expect(!input.canSendKeyChord(["Insert"]))
        #expect(!input.canSendKeyChord(["PrintScreen"]))
        #expect(!input.canSendKeyChord(["ScrollLock"]))
        #expect(!input.canSendKeyChord(["Pause"]))
        #expect(!input.canSendKeyChord(["ContextMenu"]))
        #expect(!input.canSendKeyChord(["ControlLeft", "PrintScreen"]))
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func sendRemoteKeyChordOverWebSocketReleasesHeldModifiersWithoutDroppingCapture() async throws {
        let server = try #require(await ShortcutLoopbackServer())
        defer { server.stop() }
        let (input, ws, transport) = try await makeConnectedWSInput(server: server)
        defer {
            input.disconnectGLKVMWebSocket()
            _ = transport
        }
        input.tapPulseDurationNs = 5_000_000
        input.isKeyboardCaptureEnabled = true

        // Send a multi-key chord and a Mac-unmapped key
        input.sendRemoteKeyChord(["ControlLeft", "AltLeft", "Delete"])
        input.sendRemoteKeyChord(["PrintScreen"])
        await input.lastHIDTransition?.value

        try await ws.sendHidKey(key: "F24", state: false)
        let basicFrames = await server.waitForFrames(before: frameKey("F24", down: false)).map(\.data)
        #expect(basicFrames == [
            frameKey("ControlLeft", down: true),
            frameKey("AltLeft", down: true),
            frameKey("Delete", down: true),
            frameKey("Delete", down: false),
            frameKey("AltLeft", down: false),
            frameKey("ControlLeft", down: false),
            frameKey("PrintScreen", down: true),
            frameKey("PrintScreen", down: false),
        ])

        server.clearFrames()

        // Hold modifiers before sending chord; verify they are released ahead of the chord
        // and keyboard capture / exclusive state stays intact.
        let shiftCode = try #require(KeyboardHID.macKeyCode(forHIDName: "ShiftLeft"))
        let cmdCode = try #require(KeyboardHID.macKeyCode(forHIDName: "MetaLeft"))
        input.sendKeyEvent(KeyEvent(keyCode: shiftCode, isKeyDown: true, modifiers: .shift, timestamp: 1))
        #if os(macOS)
        input.sendKeyEvent(KeyEvent(keyCode: cmdCode, isKeyDown: true, modifiers: .command, timestamp: 2))
        input.activeCommandKeyCode = cmdCode
        input.pendingCommandKeyCode = cmdCode
        input.commandKeySentToRemote = true
        let dummyExclusive = ExclusiveKeyboard(window: NSWindow(), receive: { _ in }, release: {})
        input.exclusiveKeyboard = dummyExclusive
        #else
        input.sendKeyEvent(KeyEvent(keyCode: cmdCode, isKeyDown: true, modifiers: .command, timestamp: 2))
        #endif

        input.sendRemoteKeyChord(["AltLeft", "Tab"])
        await input.lastHIDTransition?.value
        #expect(input.isKeyboardCaptureEnabled)
        #if os(macOS)
        #expect(input.hasExclusiveControl)
        #expect(input.exclusiveKeyboard === dummyExclusive)
        #expect(input.pendingCommandKeyCode == nil)
        #expect(input.activeCommandKeyCode == nil)
        #expect(!input.commandKeySentToRemote)
        input.exclusiveKeyboard = nil
        #else
        #expect(input.clipboardCapture.resumeModifiers(flags: [.shift, .command]) == [shiftCode, cmdCode])
        #endif

        try await ws.sendHidKey(key: "F24", state: false)
        let modifierFrames = await server.waitForFrames(before: frameKey("F24", down: false)).map(\.data)
        #expect(modifierFrames == [
            frameKey("ShiftLeft", down: true),
            frameKey("MetaLeft", down: true),
            frameKey("MetaLeft", down: false),
            frameKey("ShiftLeft", down: false),
            frameKey("AltLeft", down: true),
            frameKey("Tab", down: true),
            frameKey("Tab", down: false),
            frameKey("AltLeft", down: false),
        ])
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func sendRemoteKeyChordOverWebRTCAndRespectsGates() {
        let transport = RecordingInputTransport()
        let input = InputManager()
        input.setTransportMode(.webRTC)
        input.setup(with: transport)

        // Mapped chord sends press in order and release in reverse
        input.sendRemoteKeyChord(["ControlLeft", "AltLeft", "Delete"])
        let ctrl = Int(KeyboardHID.macKeyCode(forHIDName: "ControlLeft")!)
        let alt = Int(KeyboardHID.macKeyCode(forHIDName: "AltLeft")!)
        let del = Int(KeyboardHID.macKeyCode(forHIDName: "Delete")!)
        #expect(transport.events.count == 6)
        #expect(transport.events.map { $0.data["keyCode"] } == [.int(ctrl), .int(alt), .int(del), .int(del), .int(alt), .int(ctrl)])
        #expect(transport.events.map { $0.data["isKeyDown"] } == [.bool(true), .bool(true), .bool(true), .bool(false), .bool(false), .bool(false)])

        // Unmapped key and view-only no-op cleanly
        transport.clearEvents()
        input.sendRemoteKeyChord(["PrintScreen"])
        #expect(transport.events.isEmpty)

        input.setViewOnly(true)
        input.sendRemoteKeyChord(["Escape"])
        #expect(transport.events.isEmpty)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func deviceShortcutsPopulateOnConfigRefreshAndClearOnSwitchOrNil() async throws {
        StubConfigURLProtocol.reset()
        defer { StubConfigURLProtocol.reset() }

        let suite = "Overlook.DeviceShortcuts.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let hostA = "device-a.invalid"
        let hostB = "device-b.invalid"
        StubConfigURLProtocol.setResponder(for: hostA) { _ in
            (200, #"{"ok":true,"result":{"success":true,"config":{"keymap":"en-us","is_absolute_mouse":true,"shortcuts":[{"label":"BIOS","keys":["Delete"]},{"label":"Task Mgr","keys":["ControlLeft","ShiftLeft","Escape"]}]}}}"#)
        }
        StubConfigURLProtocol.setResponder(for: hostB) { _ in
            (200, #"{"ok":true,"result":{"success":true,"config":{"keymap":"de","is_absolute_mouse":true,"shortcuts":[{"label":"Terminal","keys":["ControlLeft","AltLeft","KeyT"]}]}}}"#)
        }

        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [StubConfigURLProtocol.self]
        let clientA = try GLKVMClient(host: hostA, allowInsecureTLS: false, configuration: sessionConfig, defaults: defaults)
        let clientB = try GLKVMClient(host: hostB, allowInsecureTLS: false, configuration: sessionConfig, defaults: defaults)

        let input = InputManager()
        #expect(input.deviceShortcuts.isEmpty)

        input.setGLKVMClient(clientA)
        let deadlineA = ContinuousClock.now + .seconds(2)
        while input.deviceShortcuts.isEmpty, ContinuousClock.now < deadlineA {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(input.deviceShortcuts == [
            GLKVMSystemConfigShortcut(keys: ["Delete"], label: "BIOS"),
            GLKVMSystemConfigShortcut(keys: ["ControlLeft", "ShiftLeft", "Escape"], label: "Task Mgr"),
        ])

        // Switching to a different device clears prior shortcuts synchronously, then loads the new ones
        input.setGLKVMClient(clientB)
        #expect(input.deviceShortcuts.isEmpty)
        let deadlineB = ContinuousClock.now + .seconds(2)
        while input.deviceShortcuts.isEmpty, ContinuousClock.now < deadlineB {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(input.deviceShortcuts == [
            GLKVMSystemConfigShortcut(keys: ["ControlLeft", "AltLeft", "KeyT"], label: "Terminal"),
        ])

        // Clearing client clears deviceShortcuts
        input.setGLKVMClient(nil)
        #expect(input.deviceShortcuts.isEmpty)

        // Direct setter works too
        let custom = [GLKVMSystemConfigShortcut(keys: ["MetaLeft", "KeyR"], label: "Run")]
        input.setDeviceShortcuts(custom)
        #expect(input.deviceShortcuts == custom)
    }
}
