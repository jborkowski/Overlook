#if os(macOS)
import AppKit
import Carbon
import Foundation
import Network
import OverlookDevice
import OverlookFoundation
@testable import OverlookInput
import Security
import Testing

private func makeSelfSignedNWIdentity() throws -> sec_identity_t {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("overlook-input-tls-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let keyPath = tempDir.appendingPathComponent("key.pem").path
    let certPath = tempDir.appendingPathComponent("cert.pem").path
    let p12Path = tempDir.appendingPathComponent("id.p12").path

    func runOpenSSL(_ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        process.arguments = arguments
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    try runOpenSSL(["req", "-x509", "-newkey", "rsa:2048", "-keyout", keyPath, "-out", certPath, "-days", "1", "-nodes", "-subj", "/CN=127.0.0.1"])
    try runOpenSSL(["pkcs12", "-export", "-out", p12Path, "-inkey", keyPath, "-in", certPath, "-passout", "pass:testpass"])

    let p12Data = try Data(contentsOf: URL(fileURLWithPath: p12Path))
    var items: CFArray?
    let status = SecPKCS12Import(
        p12Data as CFData,
        [kSecImportExportPassphrase as String: "testpass", kSecImportToMemoryOnly as String: kCFBooleanTrue!] as CFDictionary,
        &items
    )
    try #require(status == errSecSuccess)
    let dicts = try #require(items as? [[String: Any]])
    let secIdentity = try #require(dicts.first?[kSecImportItemIdentity as String]) as! SecIdentity
    return try #require(sec_identity_create(secIdentity))
}

private final class LoopbackHIDServer: @unchecked Sendable {
    struct FrameRecord: Sendable {
        let data: Data
        let receivedNs: UInt64
    }

    enum LifecycleEvent: Equatable, Sendable {
        case opened(Int)
        case closed(Int)
    }

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var nextWSID = 1
        var connections: [ObjectIdentifier: NWConnection] = [:]
        var wsIDs: [ObjectIdentifier: Int] = [:]
        var frames: [FrameRecord] = []
        var lifecycle: [LifecycleEvent] = []
        var frameWaiters: [CheckedContinuation<Void, Never>] = []
        var lifecycleWaiters: [CheckedContinuation<Void, Never>] = []
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.input.dedup.loopback", qos: .userInteractive)
    private let state = State()

    var port: UInt16? { listener.port?.rawValue }

    init?(tlsIdentity: sec_identity_t? = nil) async {
        let state = self.state
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        wsOptions.setClientRequestHandler(queue) { _, _ in
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: nil, additionalHeaders: nil)
        }
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        let tlsOptions: NWProtocolTLS.Options?
        if let tlsIdentity {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, tlsIdentity)
            tlsOptions = tls
        } else {
            tlsOptions = nil
        }
        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        params.allowLocalEndpointReuse = true

        _ = state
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
                // Only WebSocket connections reach .ready on an NWProtocolWebSocket listener;
                // non-WebSocket HTTP probes (like /api/system/get_config) fail before .ready.
                let wsID = self.state.lock.withLock { () -> Int in
                    let id = self.state.nextWSID
                    self.state.nextWSID += 1
                    self.state.wsIDs[key] = id
                    return id
                }
                self.recordLifecycle(.opened(wsID))
                self.receiveNext(on: conn, key: key)
            case .failed, .cancelled:
                self.handleClosed(key: key)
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
                    self.handleClosed(key: key)
                    return
                default:
                    break
                }
            }
            if error != nil || (isComplete && meta == nil && (data?.isEmpty ?? true)) {
                conn.cancel()
                self.handleClosed(key: key)
                return
            }
            self.receiveNext(on: conn, key: key)
        }
    }

    private func handleClosed(key: ObjectIdentifier) {
        let closedID = state.lock.withLock { () -> Int? in
            state.connections.removeValue(forKey: key)
            return state.wsIDs.removeValue(forKey: key)
        }
        if let closedID {
            recordLifecycle(.closed(closedID))
        }
    }

    private func recordLifecycle(_ event: LifecycleEvent) {
        let waiters = state.lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            state.lifecycle.append(event)
            let w = state.lifecycleWaiters
            state.lifecycleWaiters.removeAll()
            return w
        }
        waiters.forEach { $0.resume() }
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

    func allFrames() -> [FrameRecord] {
        state.lock.withLock { state.frames }
    }

    func clearFrames() {
        state.lock.withLock { state.frames.removeAll() }
    }

    func lifecycleEvents() -> [LifecycleEvent] {
        state.lock.withLock { state.lifecycle }
    }

    func waitForBinaryFrames(count: Int) async -> [FrameRecord] {
        while true {
            let current = state.lock.withLock { state.frames }
            if current.count >= count { return current }
            await withCheckedContinuation { continuation in
                state.lock.withLock {
                    if state.frames.count >= count {
                        continuation.resume()
                    } else {
                        state.frameWaiters.append(continuation)
                    }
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

    func waitForLifecycle(until predicate: @escaping @Sendable ([LifecycleEvent]) -> Bool) async -> [LifecycleEvent] {
        while true {
            let current = state.lock.withLock { state.lifecycle }
            if predicate(current) { return current }
            await withCheckedContinuation { continuation in
                state.lock.withLock {
                    if predicate(state.lifecycle) {
                        continuation.resume()
                    } else {
                        state.lifecycleWaiters.append(continuation)
                    }
                }
            }
        }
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

private func frameMove(_ x: Int, _ y: Int) -> Data {
    let sx = Int16(clamping: x)
    let sy = Int16(clamping: y)
    let ux = UInt16(bitPattern: sx)
    let uy = UInt16(bitPattern: sy)
    return Data([0x03, UInt8((ux >> 8) & 0xFF), UInt8(ux & 0xFF), UInt8((uy >> 8) & 0xFF), UInt8(uy & 0xFF)])
}

private func frameMouseButton(_ name: String, down: Bool) -> Data {
    Data([0x02, down ? 0x01 : 0x00]) + Data(name.utf8)
}

private func frameKey(_ name: String, down: Bool) -> Data {
    Data([0x01, down ? 0x01 : 0x00]) + Data(name.utf8)
}

private func percentile(_ p: Double, inSorted sorted: [Double]) -> Double {
    guard !sorted.isEmpty else { return 0 }
    let idx = max(0, min(sorted.count - 1, Int(ceil(p * Double(sorted.count))) - 1))
    return sorted[idx]
}

@Suite(.serialized)
struct InputDeduplicationAndLatencyTests {
    @MainActor
    private func makeConnectedInput(server: LoopbackHIDServer) async throws -> (InputManager, GLKVMClient.WebSocketClient) {
        let port = try #require(server.port)
        let ws = GLKVMClient.WebSocketClient(
            session: URLSession(configuration: .default),
            request: URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/api/ws?stream=1&events=0")!)
        )
        await ws.connect()
        _ = await server.waitForLifecycle { $0.contains(.opened(1)) }
        let input = InputManager()
        input.glkvmWebSocketClient = ws
        input.isMouseCaptureEnabled = true
        input.isKeyboardCaptureEnabled = true
        return (input, ws)
    }

    // MARK: - Mouse Click Deduplication & Tap Pulse

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func duplicateMouseDownIsSuppressed() async throws {
        let server = try #require(await LoopbackHIDServer())
        defer { server.stop() }
        let (input, ws) = try await makeConnectedInput(server: server)
        defer { input.disconnectGLKVMWebSocket() }

        let viewSize = CGSize(width: 100, height: 100)
        let point = CGPoint(x: 50, y: 50)
        input.handleVideoMouseButton(button: .left, isDown: true, pointInView: point, viewSize: viewSize, videoSize: nil)
        input.handleVideoMouseButton(button: .left, isDown: true, pointInView: point, viewSize: viewSize, videoSize: nil)
        input.handleVideoMouseButton(button: .left, isDown: false, pointInView: point, viewSize: viewSize, videoSize: nil)
        input.handleVideoMouseButton(button: .left, isDown: false, pointInView: point, viewSize: viewSize, videoSize: nil)

        try await ws.sendHidKey(key: "F24", state: false)
        let frames = await server.waitForFrames(before: frameKey("F24", down: false)).map(\.data)
        #expect(frames == [
            frameMove(0, 0),
            frameMouseButton("left", down: true),
            frameMove(0, 0),
            frameMouseButton("left", down: false),
        ])
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func sendVideoMouseTapEmitsThreeFramesWithDwellAndOmitsRedundantMoves() async throws {
        let server = try #require(await LoopbackHIDServer())
        defer { server.stop() }
        let (input, ws) = try await makeConnectedInput(server: server)
        defer { input.disconnectGLKVMWebSocket() }

        let viewSize = CGSize(width: 100, height: 100)
        let point = CGPoint(x: 100, y: 0) // (32767, -32767)
        input.sendVideoMouseTap(button: .left, pointInView: point, viewSize: viewSize, videoSize: nil)

        let records = await server.waitForBinaryFrames(count: 3)
        #expect(records.map(\.data) == [
            frameMove(32767, -32767),
            frameMouseButton("left", down: true),
            frameMouseButton("left", down: false),
        ])
        let dwellNs = records[2].receivedNs &- records[1].receivedNs
        #expect(dwellNs >= 24_000_000 && dwellNs < 150_000_000)

        // Second tap at identical target on the same epoch omits move altogether.
        server.clearFrames()
        input.sendVideoMouseTap(button: .left, pointInView: point, viewSize: viewSize, videoSize: nil)
        let deadline = ContinuousClock.now + .milliseconds(150)
        while !input.pendingMouseTapReleases.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2), tolerance: .zero, clock: .continuous)
        }
        #expect(input.pendingMouseTapReleases.isEmpty)
        try await ws.sendHidKey(key: "F24", state: false)
        let secondTapFrames = await server.waitForFrames(before: frameKey("F24", down: false)).map(\.data)
        #expect(secondTapFrames == [
            frameMouseButton("left", down: true),
            frameMouseButton("left", down: false),
        ])
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func rapidSecondClickFlushesPendingTapReleaseSynchronouslyAheadOfNewPress() async throws {
        let server = try #require(await LoopbackHIDServer())
        defer { server.stop() }
        let (input, ws) = try await makeConnectedInput(server: server)
        defer { input.disconnectGLKVMWebSocket() }

        let viewSize = CGSize(width: 100, height: 100)
        input.sendVideoMouseTap(
            button: .left,
            pointInView: CGPoint(x: 0, y: 0),
            viewSize: viewSize,
            videoSize: nil,
            dwellNs: 200_000_000
        )
        try await Task.sleep(for: .milliseconds(5))
        input.sendVideoMouseTap(
            button: .left,
            pointInView: CGPoint(x: 100, y: 100),
            viewSize: viewSize,
            videoSize: nil,
            dwellNs: 25_000_000
        )

        let deadline = ContinuousClock.now + .milliseconds(150)
        while !input.pendingMouseTapReleases.isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(2), tolerance: .zero, clock: .continuous)
        }
        #expect(input.pendingMouseTapReleases.isEmpty)
        try await ws.sendHidKey(key: "F24", state: false)
        let frames = await server.waitForFrames(before: frameKey("F24", down: false)).map(\.data)
        #expect(frames == [
            frameMove(-32767, -32767),
            frameMouseButton("left", down: true),
            frameMouseButton("left", down: false),
            frameMove(32767, 32767),
            frameMouseButton("left", down: true),
            frameMouseButton("left", down: false),
        ])
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func disconnectAndEpochCancelPendingTapReleaseWithoutLeakingToNewSocket() async throws {
        let server = try #require(await LoopbackHIDServer())
        defer { server.stop() }
        let (input, _) = try await makeConnectedInput(server: server)

        let viewSize = CGSize(width: 100, height: 100)
        input.sendVideoMouseTap(
            button: .left,
            pointInView: CGPoint(x: 50, y: 50),
            viewSize: viewSize,
            videoSize: nil,
            dwellNs: 80_000_000
        )
        _ = await server.waitForBinaryFrames(count: 2)

        let epochBeforeDisconnect = input.connectionEpoch
        input.disconnectGLKVMWebSocket()
        #expect(input.connectionEpoch > epochBeforeDisconnect)

        // Attach a fresh socket on the new epoch before the 80 ms timer would have fired.
        let port = try #require(server.port)
        let ws2 = GLKVMClient.WebSocketClient(
            session: URLSession(configuration: .default),
            request: URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/api/ws?stream=1&events=0")!)
        )
        await ws2.connect()
        _ = await server.waitForLifecycle { $0.contains(.opened(2)) }
        server.clearFrames()
        input.glkvmWebSocketClient = ws2
        defer { input.disconnectGLKVMWebSocket() }

        try await Task.sleep(for: .milliseconds(110))
        try await ws2.sendHidKey(key: "F24", state: false)
        let leaked = await server.waitForFrames(before: frameKey("F24", down: false)).map(\.data)
        #expect(leaked.isEmpty)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func deadlinePacedMouseMoveSkipsDuplicateAbsolutePoints() async throws {
        let server = try #require(await LoopbackHIDServer())
        defer { server.stop() }
        let (input, ws) = try await makeConnectedInput(server: server)
        defer { input.disconnectGLKVMWebSocket() }

        let viewSize = CGSize(width: 100, height: 100)
        input.handleVideoMouseMove(pointInView: CGPoint(x: 50, y: 50), viewSize: viewSize, videoSize: nil)
        try await Task.sleep(for: .milliseconds(20))
        input.handleVideoMouseMove(pointInView: CGPoint(x: 50, y: 50), viewSize: viewSize, videoSize: nil)
        try await Task.sleep(for: .milliseconds(20))
        input.handleVideoMouseMove(pointInView: CGPoint(x: 75, y: 25), viewSize: viewSize, videoSize: nil)
        try await Task.sleep(for: .milliseconds(20))

        try await ws.sendHidKey(key: "F24", state: false)
        let frames = await server.waitForFrames(before: frameKey("F24", down: false)).map(\.data)
        #expect(frames == [
            frameMove(0, 0),
            frameMove(16384, -16384),
        ])
    }

    // MARK: - Keyboard Deduplication, Dwell, Release & Watchdog

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func keyboardDedupAndIsARepeatAndExclusiveKeyboardRelease() async throws {
        let server = try #require(await LoopbackHIDServer())
        defer { server.stop() }
        let (input, ws) = try await makeConnectedInput(server: server)
        defer { input.disconnectGLKVMWebSocket() }

        // 1. sendKeyEvent suppresses duplicate keyDown for held keyCode and duplicate resolved HID key.
        input.sendKeyEvent(KeyEvent(keyCode: UInt16(kVK_ANSI_A), isKeyDown: true, modifiers: [], timestamp: 1))
        input.sendKeyEvent(KeyEvent(keyCode: UInt16(kVK_ANSI_A), isKeyDown: true, modifiers: [], timestamp: 2))
        input.sendKeyEvent(KeyEvent(keyCode: UInt16(kVK_ANSI_A), isKeyDown: false, modifiers: [], timestamp: 3))

        // 2. macOS NSEvent isARepeat == true on keyDown is suppressed.
        let initialDown = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 4,
            windowNumber: 0, context: nil, characters: "s", charactersIgnoringModifiers: "s",
            isARepeat: false, keyCode: UInt16(kVK_ANSI_S)
        ))
        let repeatedDown = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 5,
            windowNumber: 0, context: nil, characters: "s", charactersIgnoringModifiers: "s",
            isARepeat: true, keyCode: UInt16(kVK_ANSI_S)
        ))
        let keyUp = try #require(NSEvent.keyEvent(
            with: .keyUp, location: .zero, modifierFlags: [], timestamp: 6,
            windowNumber: 0, context: nil, characters: "s", charactersIgnoringModifiers: "s",
            isARepeat: false, keyCode: UInt16(kVK_ANSI_S)
        ))
        input.handleKeyEvent(initialDown)
        input.handleKeyEvent(repeatedDown)
        input.handleKeyEvent(keyUp)
        // Even if released first, a stray repeat event never presses the key again.
        input.handleKeyEvent(repeatedDown)

        try await ws.sendHidKey(key: "F24", state: false)
        let frames = await server.waitForFrames(before: frameKey("F24", down: false)).map(\.data)
        #expect(frames == [
            frameKey("KeyA", down: true),
            frameKey("KeyA", down: false),
            frameKey("KeyS", down: true),
            frameKey("KeyS", down: false),
        ])

        // 3. ExclusiveKeyboard KeyboardRelease.action ignores untracked modifier release while preserving held release.
        let release = KeyboardRelease.controlShiftEscape
        #expect(release.action(type: .flagsChanged, keyCode: UInt16(kVK_Command), flags: [], wasHeld: false) == .ignore)
        #expect(release.action(type: .flagsChanged, keyCode: UInt16(kVK_Command), flags: [], wasHeld: true) == .send(false))
        #expect(release.action(type: .flagsChanged, keyCode: UInt16(kVK_RightCommand), flags: .command, wasHeld: true) == .send(false))
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func chordAndStrokeDwellAndImmediateCancellationCleanup() async throws {
        let server = try #require(await LoopbackHIDServer())
        defer { server.stop() }
        let (input, _) = try await makeConnectedInput(server: server)
        defer { input.disconnectGLKVMWebSocket() }
        let transport = RecordingInputTransport()
        input.setup(with: transport)

        // 1. Remote chord (Ctrl+Alt+Delete) honors >= 24 ms dwell.
        input.performRemoteKeyboardAction(.ctrlAltDelete)
        let chordFrames = await server.waitForBinaryFrames(count: 6)
        #expect(chordFrames.map(\.data) == [
            frameKey("ControlLeft", down: true),
            frameKey("AltLeft", down: true),
            frameKey("Delete", down: true),
            frameKey("Delete", down: false),
            frameKey("AltLeft", down: false),
            frameKey("ControlLeft", down: false),
        ])
        let chordDwell = chordFrames[3].receivedNs &- chordFrames[2].receivedNs
        #expect(chordDwell >= 24_000_000)

        // 2. startTypingPassword enforces dwell and immediately releases pressed.reversed() on cancel.
        let client = try GLKVMClient(host: "127.0.0.1", port: Int(try #require(server.port)), allowInsecureTLS: false)
        input.glkvmClient = client
        var recorded: [(key: String, down: Bool, timeNs: UInt64)] = []
        var firstPressContinuation: CheckedContinuation<Void, Never>?

        input.tapPulseDurationNs = 300_000_000
        let task = input.startTypingPassword(
            "Ab",
            layout: .qwertyUS,
            pressReturn: false,
            client: client,
            stillActive: { true },
            dispatchKey: { key, state in
                recorded.append((key, state, DispatchTime.now().uptimeNanoseconds))
                if key == "KeyA" && state {
                    firstPressContinuation?.resume()
                    firstPressContinuation = nil
                }
            }
        )
        await withCheckedContinuation { firstPressContinuation = $0 }
        let cancelStartNs = DispatchTime.now().uptimeNanoseconds
        try await Task.sleep(for: .milliseconds(5))
        input.cancelPaste()
        await task?.value
        let cancelElapsedNs = DispatchTime.now().uptimeNanoseconds &- cancelStartNs

        #expect(cancelElapsedNs < 100_000_000)
        #expect(recorded.map { ($0.key, $0.down) }.contains { $0 == ("KeyA", false) })
        #expect(recorded.map { ($0.key, $0.down) }.contains { $0 == ("ShiftLeft", false) })
        #expect(!recorded.contains { $0.key == "KeyB" })

        // Verify default >= 24 ms dwell on sendHIDStroke.
        recorded.removeAll()
        input.tapPulseDurationNs = InputManager.defaultTapPulseDurationNs
        let normalTask = input.startTypingPassword(
            "a",
            layout: .qwertyUS,
            pressReturn: false,
            client: client,
            stillActive: { true },
            dispatchKey: { key, state in
                recorded.append((key, state, DispatchTime.now().uptimeNanoseconds))
            }
        )
        await normalTask?.value
        #expect(recorded.count == 2)
        #expect(recorded[1].timeNs &- recorded[0].timeNs >= 24_000_000)
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func unconditionalKeyReleaseAndExtraModifiersPreservePhysicalModifiers() async throws {
        let server = try #require(await LoopbackHIDServer())
        defer { server.stop() }
        let (input, ws) = try await makeConnectedInput(server: server)
        defer { input.disconnectGLKVMWebSocket() }
        let transport = RecordingInputTransport()
        input.setup(with: transport)

        let controlLeft = UInt16(kVK_Control)
        let keyA = UInt16(kVK_ANSI_A)

        // Physically hold ControlLeft.
        input.handleHardwareKeyCode(controlLeft, isDown: true, flags: .control)
        // Press KeyA with virtual extraModifiers = [.control, .shift] (control already physically held).
        input.handleHardwareKeyCode(keyA, isDown: true, flags: .control, extraModifiers: [.control, .shift])

        // Disable capture and drop transport readiness before keyUp arrives.
        input.isKeyboardCaptureEnabled = false
        transport.isConnected = false

        // Press while unready is ignored, but keyUp MUST still release KeyA and synthetic ShiftLeft,
        // leaving physically held ControlLeft down until ControlLeft itself is released.
        input.handleHardwareKeyCode(UInt16(kVK_ANSI_B), isDown: true, flags: [])
        input.handleHardwareKeyCode(keyA, isDown: false, flags: .control)
        input.handleHardwareKeyCode(controlLeft, isDown: false, flags: [])

        try await ws.sendHidKey(key: "F24", state: false)
        let frames = await server.waitForFrames(before: frameKey("F24", down: false)).map(\.data)
        #expect(frames == [
            frameKey("ControlLeft", down: true),
            frameKey("ShiftLeft", down: true),
            frameKey("KeyA", down: true),
            frameKey("KeyA", down: false),
            frameKey("ShiftLeft", down: false),
            frameKey("ControlLeft", down: false),
        ])
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func transitionTriggeredHeldInputWatchdogProtectsHeadlessAndActiveHolds() async throws {
        let server = try #require(await LoopbackHIDServer())
        defer { server.stop() }
        let (input, ws) = try await makeConnectedInput(server: server)
        defer { input.disconnectGLKVMWebSocket() }
        input.heldInputWatchdogIntervalNs = 20_000_000

        // 1. Headless (transport == nil -> wasReadyForHeldInput == false): hold stays active.
        input.sendKeyEvent(KeyEvent(keyCode: UInt16(kVK_Shift), isKeyDown: true, modifiers: .shift, timestamp: 1))
        try await Task.sleep(for: .milliseconds(90))
        try await ws.sendHidKey(key: "F24", state: false)
        let headlessFrames = await server.waitForFrames(before: frameKey("F24", down: false)).map(\.data)
        #expect(headlessFrames == [frameKey("ShiftLeft", down: true)])

        // Clean up and arm a ready session.
        input.sendKeyEvent(KeyEvent(keyCode: UInt16(kVK_Shift), isKeyDown: false, modifiers: [], timestamp: 2))
        _ = await server.waitForBinaryFrames(count: 3)
        server.clearFrames()

        let transport = RecordingInputTransport()
        @MainActor final class SceneState { var active = true }
        let sceneState = SceneState()
        input.isSceneOrWindowActive = { sceneState.active }
        input.setup(with: transport)

        // 2. While connected & focused, long hold is never cut off.
        input.sendKeyEvent(KeyEvent(keyCode: UInt16(kVK_Shift), isKeyDown: true, modifiers: .shift, timestamp: 3))
        input.handleVideoMouseButton(button: .left, isDown: true, pointInView: CGPoint(x: 50, y: 50),
                                     viewSize: CGSize(width: 100, height: 100), videoSize: nil)
        try await Task.sleep(for: .milliseconds(90))
        try await ws.sendHidKey(key: "F24", state: false)
        let stillHeldFrames = await server.waitForFrames(before: frameKey("F24", down: false)).map(\.data)
        #expect(stillHeldFrames == [
            frameKey("ShiftLeft", down: true),
            frameMove(0, 0),
            frameMouseButton("left", down: true),
        ])

        // 3. true -> false transition of active scene triggers watchdog release.
        server.clearFrames()
        sceneState.active = false
        let released = await server.waitForBinaryFrames(count: 2).map(\.data)
        #expect(Set(released) == Set([
            frameMouseButton("left", down: false),
            frameKey("ShiftLeft", down: false),
        ]))
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func reconnectAwaitsPendingDisconnectAndRespects150msTimeout() async throws {
        let identity = try makeSelfSignedNWIdentity()
        let server = try #require(await LoopbackHIDServer(tlsIdentity: identity))
        defer { server.stop() }
        let port = Int(try #require(server.port))
        let suite = "Overlook.ReconnectTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = try GLKVMClient(host: "127.0.0.1", port: port, allowInsecureTLS: true, defaults: defaults)

        let input = InputManager()
        let initialEpoch = input.connectionEpoch
        input.setGLKVMClient(client)
        #expect(input.connectionEpoch > initialEpoch)
        _ = await server.waitForLifecycle { $0.contains(.opened(1)) }

        let beforeReconnect = input.connectionEpoch
        await input.reconnectGLKVMWebSocket()
        #expect(input.connectionEpoch > beforeReconnect)

        let events = await server.waitForLifecycle { $0.contains(.closed(1)) && $0.contains(.opened(2)) }
        let closeIdx = try #require(events.firstIndex(of: .closed(1)))
        let openIdx = try #require(events.firstIndex(of: .opened(2)))
        #expect(closeIdx < openIdx)

        // Transport mode switches also advance connectionEpoch.
        let beforeModeSwitch = input.connectionEpoch
        input.setTransportMode(.webRTC)
        #expect(input.connectionEpoch > beforeModeSwitch)
        let afterWebRTC = input.connectionEpoch
        input.setTransportMode(.glkvmWebSocket)
        #expect(input.connectionEpoch > afterWebRTC)

        // Stalled disconnect is bounded by 150 ms timeout.
        input.pendingDisconnectTask = Task {
            try? await Task.sleep(for: .seconds(5))
        }
        let startNs = DispatchTime.now().uptimeNanoseconds
        await input.reconnectGLKVMWebSocket()
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0
        #expect(elapsedMs >= 130.0 && elapsedMs < 400.0)
        input.setGLKVMClient(nil)
    }

    // MARK: - SpatialClickStateMachine

    @Test func spatialClickStateMachineTransitions() {
        var sm = SpatialClickStateMachine(touchKind: .indirect)
        let p1 = CGPoint(x: 100, y: 100)

        // 1. Single tap emits one click.
        #expect(sm.touchBegan(at: p1, time: 1.0) == .none)
        #expect(sm.isTrackingFirstTap)
        #expect(sm.touchMoved(to: CGPoint(x: 105, y: 104), time: 1.05) == .none)
        #expect(sm.touchEnded(at: CGPoint(x: 106, y: 104), time: 1.10) == .emitTap(at: p1))

        // 2. Micro-bounce < 45 ms on .indirect is suppressed.
        #expect(sm.touchBegan(at: p1, time: 1.12) == .none)
        #expect(sm.isSuppressingBounce)
        #expect(sm.touchEnded(at: p1, time: 1.14) == .none)

        // .direct has 0 ms bounce refractory window.
        var direct = SpatialClickStateMachine(touchKind: .direct)
        #expect(direct.touchBegan(at: p1, time: 1.0) == .none)
        #expect(direct.touchEnded(at: p1, time: 1.05) == .emitTap(at: p1))
        #expect(direct.touchBegan(at: p1, time: 1.07) == .none)
        #expect(direct.isArmedSecondTap)
        #expect(direct.touchEnded(at: p1, time: 1.11) == .emitTap(at: p1))

        // 3. Intentional double-tap without drag -> 2 clean clicks.
        #expect(sm.touchBegan(at: p1, time: 2.0) == .none)
        #expect(sm.touchEnded(at: p1, time: 2.05) == .emitTap(at: p1))
        #expect(sm.touchBegan(at: CGPoint(x: 105, y: 103), time: 2.20) == .none)
        #expect(sm.isArmedSecondTap)
        #expect(!sm.isDoubleTapDragging)
        #expect(sm.touchMoved(to: CGPoint(x: 108, y: 105), time: 2.24) == .none)
        #expect(sm.touchEnded(at: CGPoint(x: 108, y: 105), time: 2.27) == .emitTap(at: p1))

        // 4. Double-tap-drag by distance (> 8 pt).
        #expect(sm.touchBegan(at: p1, time: 3.0) == .none)
        #expect(sm.touchEnded(at: p1, time: 3.05) == .emitTap(at: p1))
        #expect(sm.touchBegan(at: p1, time: 3.15) == .none)
        #expect(sm.isArmedSecondTap)
        #expect(sm.touchMoved(to: CGPoint(x: 112, y: 100), time: 3.18) == .beginDrag(at: p1))
        #expect(sm.isDoubleTapDragging)
        #expect(sm.touchEnded(at: CGPoint(x: 150, y: 140), time: 3.50) == .endDrag(at: CGPoint(x: 150, y: 140)))

        // 5. Double-tap-drag by hold timer (>= 120 ms).
        #expect(sm.touchBegan(at: p1, time: 4.0) == .none)
        #expect(sm.touchEnded(at: p1, time: 4.04) == .emitTap(at: p1))
        #expect(sm.touchBegan(at: p1, time: 4.14) == .none)
        #expect(sm.holdTimerExpired(at: 4.20) == .none)
        #expect(sm.holdTimerExpired(at: 4.26) == .beginDrag(at: p1))
        #expect(sm.isDoubleTapDragging)
        #expect(sm.touchEnded(at: CGPoint(x: 130, y: 120), time: 4.40) == .endDrag(at: CGPoint(x: 130, y: 120)))

        // 6. > 12 pt move on .indirect starts moving immediately without 22 pt deadzone.
        #expect(sm.touchBegan(at: p1, time: 5.0) == .none)
        #expect(sm.touchMoved(to: CGPoint(x: 113, y: 100), time: 5.04) == .beginMove)
        #expect(sm.isMoving)
        #expect(sm.touchEnded(at: CGPoint(x: 115, y: 100), time: 5.08) == .none)

        // 7. cancelActiveFirstTap prevents tap emission when competing gesture recognizes.
        #expect(sm.touchBegan(at: p1, time: 6.0) == .none)
        sm.cancelActiveFirstTap()
        #expect(sm.touchEnded(at: p1, time: 6.04) == .none)

        // 8. recordDoubleTapCandidate == false prevents double-tap-drag after right-click while preserving bounce guard.
        #expect(sm.touchBegan(at: p1, time: 7.0) == .none)
        #expect(sm.touchEnded(at: p1, time: 7.04, recordDoubleTapCandidate: false) == .emitTap(at: p1))
        #expect(sm.touchBegan(at: p1, time: 7.06) == .none)
        #expect(sm.isSuppressingBounce)
        #expect(sm.touchEnded(at: p1, time: 7.08) == .none)
        #expect(sm.touchBegan(at: p1, time: 7.15) == .none)
        #expect(sm.isTrackingFirstTap)
        #expect(!sm.isArmedSecondTap)
        #expect(sm.touchEnded(at: p1, time: 7.18) == .emitTap(at: p1))
    }

    // MARK: - Loopback Dispatch-to-Wire Benchmark (§6.2)

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func loopbackInputManagerDispatchToWireBenchmark() async throws {
        let server = try #require(await LoopbackHIDServer())
        defer { server.stop() }
        let (input, ws) = try await makeConnectedInput(server: server)
        defer { input.disconnectGLKVMWebSocket() }

        // Warm up WebSocket handshake.
        try await ws.sendHidKey(key: "F24", state: false)
        _ = await server.waitForBinaryFrames(count: 1)
        server.clearFrames()
        ws.metrics.reset()

        // 1a. 100 paced single key press/release pairs (200 frames) via InputManager.
        var pacedKeyDispatchTimesNs: [UInt64] = []
        pacedKeyDispatchTimesNs.reserveCapacity(200)
        for i in 0..<100 {
            let code = UInt16(i % 2 == 0 ? kVK_ANSI_A : kVK_ANSI_B)
            pacedKeyDispatchTimesNs.append(DispatchTime.now().uptimeNanoseconds)
            input.sendKeyEvent(KeyEvent(keyCode: code, isKeyDown: true, modifiers: [], timestamp: Double(i)))
            try await Task.sleep(for: .milliseconds(1))
            pacedKeyDispatchTimesNs.append(DispatchTime.now().uptimeNanoseconds)
            input.sendKeyEvent(KeyEvent(keyCode: code, isKeyDown: false, modifiers: [], timestamp: Double(i)))
            try await Task.sleep(for: .milliseconds(1))
        }
        try await ws.sendHidKey(key: "F24", state: false)
        let pacedKeyRecords = await server.waitForFrames(before: frameKey("F24", down: false))
        #expect(pacedKeyRecords.count == 200)

        let pacedKeyLatenciesUs = zip(pacedKeyDispatchTimesNs, pacedKeyRecords).map { dispatched, record in
            Double(record.receivedNs &- dispatched) / 1_000.0
        }.sorted()
        let pacedTransportSnap = ws.metrics.snapshot()
        #expect(percentile(0.99, inSorted: pacedKeyLatenciesUs) < 10_000.0)
        print(String(
            format: "[M2 Benchmark - 100 Paced Key Pairs] frames=%d dispatchToServer(us): p50=%.1f p95=%.1f p99=%.1f max=%.1f | transport(us) p50=%.1f p95=%.1f p99=%.1f",
            pacedKeyLatenciesUs.count,
            percentile(0.50, inSorted: pacedKeyLatenciesUs),
            percentile(0.95, inSorted: pacedKeyLatenciesUs),
            percentile(0.99, inSorted: pacedKeyLatenciesUs),
            pacedKeyLatenciesUs.last ?? 0,
            pacedTransportSnap.p50Microseconds,
            pacedTransportSnap.p95Microseconds,
            pacedTransportSnap.p99Microseconds
        ))

        // 1b. 200 bursted single key press/release pairs (400 frames) via InputManager.
        server.clearFrames()
        ws.metrics.reset()
        var keyDispatchTimesNs: [UInt64] = []
        keyDispatchTimesNs.reserveCapacity(400)
        for i in 0..<200 {
            let code = UInt16(i % 2 == 0 ? kVK_ANSI_A : kVK_ANSI_B)
            keyDispatchTimesNs.append(DispatchTime.now().uptimeNanoseconds)
            input.sendKeyEvent(KeyEvent(keyCode: code, isKeyDown: true, modifiers: [], timestamp: Double(i)))
            keyDispatchTimesNs.append(DispatchTime.now().uptimeNanoseconds)
            input.sendKeyEvent(KeyEvent(keyCode: code, isKeyDown: false, modifiers: [], timestamp: Double(i)))
        }
        try await ws.sendHidKey(key: "F24", state: false)
        let keyRecords = await server.waitForFrames(before: frameKey("F24", down: false))
        #expect(keyRecords.count == 400)

        let keyLatenciesUs = zip(keyDispatchTimesNs, keyRecords).map { dispatched, record in
            Double(record.receivedNs &- dispatched) / 1_000.0
        }.sorted()
        #expect(percentile(0.99, inSorted: keyLatenciesUs) < 50_000.0)
        print(String(
            format: "[M2 Benchmark - 200 Keys] frames=%d dispatchToServer(us): p50=%.1f p95=%.1f p99=%.1f max=%.1f",
            keyLatenciesUs.count,
            percentile(0.50, inSorted: keyLatenciesUs),
            percentile(0.95, inSorted: keyLatenciesUs),
            percentile(0.99, inSorted: keyLatenciesUs),
            keyLatenciesUs.last ?? 0
        ))

        // 2. 500 120 Hz mouse moves + 20 interleaved clicks (using handleVideoMouseButton).
        server.clearFrames()
        ws.metrics.reset()
        let viewSize = CGSize(width: 1000, height: 1000)
        var clickDispatchTimesNs: [UInt64] = []
        clickDispatchTimesNs.reserveCapacity(40)
        for i in 0..<500 {
            let pt = CGPoint(x: Double((i * 7) % 900 + 50), y: Double((i * 11) % 900 + 50))
            input.handleVideoMouseMove(pointInView: pt, viewSize: viewSize, videoSize: nil)
            if i % 25 == 0 {
                clickDispatchTimesNs.append(DispatchTime.now().uptimeNanoseconds)
                input.handleVideoMouseButton(button: .left, isDown: true, pointInView: pt, viewSize: viewSize, videoSize: nil)
                clickDispatchTimesNs.append(DispatchTime.now().uptimeNanoseconds)
                input.handleVideoMouseButton(button: .left, isDown: false, pointInView: pt, viewSize: viewSize, videoSize: nil)
            }
            if i % 10 == 0 {
                try await Task.sleep(for: .milliseconds(8))
            }
        }
        await input.mouseMoveSenderTask?.value
        try await ws.sendHidKey(key: "F24", state: false)
        let mouseRecords = await server.waitForFrames(before: frameKey("F24", down: false))
        let clickButtonRecords = mouseRecords.filter { $0.data.first == 0x02 }
        #expect(clickButtonRecords.count == 40)

        let clickLatenciesUs = zip(clickDispatchTimesNs, clickButtonRecords).map { dispatched, record in
            Double(record.receivedNs &- dispatched) / 1_000.0
        }.sorted()
        let transportSnap = ws.metrics.snapshot()
        #expect(percentile(0.99, inSorted: clickLatenciesUs) < 20_000.0)
        print(String(
            format: "[M2 Benchmark - 500 Moves + 20 Clicks] clickFrames=%d clickToServer(us): p50=%.1f p95=%.1f p99=%.1f max=%.1f | transport(us) p50=%.1f p95=%.1f p99=%.1f",
            clickLatenciesUs.count,
            percentile(0.50, inSorted: clickLatenciesUs),
            percentile(0.95, inSorted: clickLatenciesUs),
            percentile(0.99, inSorted: clickLatenciesUs),
            clickLatenciesUs.last ?? 0,
            transportSnap.p50Microseconds,
            transportSnap.p95Microseconds,
            transportSnap.p99Microseconds
        ))

        // 3. 100 paced sendText("a") calls verifying synchronous press dispatch (< 111 us baseline).
        server.clearFrames()
        ws.metrics.reset()
        input.tapPulseDurationNs = 0
        var sendTextDispatchTimesNs: [UInt64] = []
        sendTextDispatchTimesNs.reserveCapacity(100)
        for _ in 0..<100 {
            sendTextDispatchTimesNs.append(DispatchTime.now().uptimeNanoseconds)
            input.sendText("a")
            try await Task.sleep(for: .milliseconds(1), tolerance: .zero, clock: .continuous)
        }
        try await ws.sendHidKey(key: "F24", state: false)
        let sendTextRecords = await server.waitForFrames(before: frameKey("F24", down: false))
        let sendTextDownRecords = sendTextRecords.filter { $0.data == frameKey("KeyA", down: true) }
        #expect(sendTextDownRecords.count == 100)
        let sendTextLatenciesUs = zip(sendTextDispatchTimesNs, sendTextDownRecords).map { dispatched, record in
            Double(record.receivedNs &- dispatched) / 1_000.0
        }.sorted()
        let sendTextTransportSnap = ws.metrics.snapshot()
        print(String(
            format: "[M2 Benchmark - 100 sendText(\"a\")] frames=%d dispatchToServer(us): p50=%.1f p95=%.1f p99=%.1f max=%.1f | transport(us) p50=%.1f p95=%.1f p99=%.1f",
            sendTextLatenciesUs.count,
            percentile(0.50, inSorted: sendTextLatenciesUs),
            percentile(0.95, inSorted: sendTextLatenciesUs),
            percentile(0.99, inSorted: sendTextLatenciesUs),
            sendTextLatenciesUs.last ?? 0,
            sendTextTransportSnap.p50Microseconds,
            sendTextTransportSnap.p95Microseconds,
            sendTextTransportSnap.p99Microseconds
        ))
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor
    func sendWakeDisplaySendsShiftTapOverWSRespectsViewOnlyAndFallsBackToREST() async throws {
        // 1. Over WebSocket while stream is stalled.
        let server = try #require(await LoopbackHIDServer())
        defer { server.stop() }
        let (input, ws) = try await makeConnectedInput(server: server)
        let transport = RecordingInputTransport(isConnected: true, isConnecting: false, isStreamStalled: true)
        input.setup(with: transport)
        input.setTransportMode(.glkvmWebSocket)
        input.glkvmWebSocketClient = ws
        input.tapPulseDurationNs = 0

        let wokeWS = await input.sendWakeDisplay()
        #expect(wokeWS)
        try await ws.sendHidKey(key: "F24", state: false)
        let wsFrames = await server.waitForFrames(before: frameKey("F24", down: false)).map(\.data)
        #expect(wsFrames == [frameKey("ShiftLeft", down: true), frameKey("ShiftLeft", down: false)])

        // 2. View-only blocks wake completely.
        server.clearFrames()
        input.setViewOnly(true)
        let wokeViewOnly = await input.sendWakeDisplay()
        #expect(!wokeViewOnly)
        try await ws.sendHidKey(key: "F24", state: false)
        let viewOnlyFrames = await server.waitForFrames(before: frameKey("F24", down: false)).map(\.data)
        #expect(viewOnlyFrames.isEmpty)
        input.setViewOnly(false)

        await ws.disconnect()

        // 3. Falls back to REST /api/hid/events/send_key when WebSocket is unavailable.
        final class WakeKeyRecorder: URLProtocol, @unchecked Sendable {
            nonisolated(unsafe) static var queries: [String] = []
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func stopLoading() {}
            override func startLoading() {
                if request.url?.path == "/api/hid/events/send_key", let query = request.url?.query {
                    Self.queries.append(query)
                }
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                self.client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client!.urlProtocol(self, didLoad: Data(#"{"ok":true,"result":{}}"#.utf8))
                self.client!.urlProtocolDidFinishLoading(self)
            }
        }
        WakeKeyRecorder.queries = []
        let restConfig = URLSessionConfiguration.ephemeral
        restConfig.protocolClasses = [WakeKeyRecorder.self]
        let restClient = try GLKVMClient(host: "wake.invalid", allowInsecureTLS: false, configuration: restConfig)
        input.glkvmWebSocketClient = nil
        input.glkvmClient = restClient

        let wokeREST = await input.sendWakeDisplay()
        #expect(wokeREST)
        #expect(WakeKeyRecorder.queries == ["key=ShiftLeft&state=true", "key=ShiftLeft&state=false"])
    }
}
#endif
