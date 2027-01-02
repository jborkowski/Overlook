import CryptoKit
import Foundation
import Network
@testable import OverlookDevice
import OverlookFoundation
import Security
import Testing

private final class DummyCustomURLProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { false }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {}
    override func stopLoading() {}
}

private struct SelfSignedIdentity: @unchecked Sendable {
    let secIdentity: SecIdentity
    let nwIdentity: sec_identity_t
    let leafFingerprint: String
}

private func makeSelfSignedIdentity(commonName: String = "127.0.0.1") throws -> SelfSignedIdentity {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("overlook-tls-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let keyPath = tempDir.appendingPathComponent("key.pem").path
    let certPath = tempDir.appendingPathComponent("cert.pem").path
    let derPath = tempDir.appendingPathComponent("cert.der").path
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

    try runOpenSSL([
        "req", "-x509", "-newkey", "rsa:2048",
        "-keyout", keyPath, "-out", certPath,
        "-days", "1", "-nodes", "-subj", "/CN=\(commonName)",
    ])
    try runOpenSSL(["x509", "-in", certPath, "-outform", "der", "-out", derPath])
    try runOpenSSL([
        "pkcs12", "-export", "-out", p12Path,
        "-inkey", keyPath, "-in", certPath,
        "-passout", "pass:testpass",
    ])

    let derData = try Data(contentsOf: URL(fileURLWithPath: derPath))
    let fingerprint = SHA256.hash(data: derData).map { String(format: "%02X", $0) }.joined(separator: ":")

    let p12Data = try Data(contentsOf: URL(fileURLWithPath: p12Path))
    var items: CFArray?
    let status = SecPKCS12Import(
        p12Data as CFData,
        [
            kSecImportExportPassphrase as String: "testpass",
            kSecImportToMemoryOnly as String: kCFBooleanTrue!,
        ] as CFDictionary,
        &items
    )
    try #require(status == errSecSuccess)

    let dicts = try #require(items as? [[String: Any]])
    let first = try #require(dicts.first)
    let secIdentity = first[kSecImportItemIdentity as String] as! SecIdentity
    let nwIdentity = try #require(sec_identity_create(secIdentity))

    return SelfSignedIdentity(
        secIdentity: secIdentity,
        nwIdentity: nwIdentity,
        leafFingerprint: fingerprint
    )
}

private final class LoopbackWebSocketServer: @unchecked Sendable {
    enum ReceivedFrame: Equatable, Sendable {
        case binary(Data, receivedNs: UInt64)
        case text(String, receivedNs: UInt64)
    }

    private final class StateBox: @unchecked Sendable {
        let lock = NSLock()
        var connections: [NWConnection] = []
        var frames: [ReceivedFrame] = []
        var waiters: [CheckedContinuation<Void, Never>] = []
        var capturedHeaders: [[(String, String)]] = []
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.loopback.ws", qos: .userInteractive)
    private let state = StateBox()

    private var lock: NSLock { state.lock }

    var port: UInt16? { listener.port?.rawValue }

    init?(identity: SelfSignedIdentity? = nil) async {
        let state = self.state
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        wsOptions.setClientRequestHandler(queue) { _, headers in
            state.lock.withLock {
                state.capturedHeaders.append(headers.map { ($0.name, $0.value) })
            }
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: nil, additionalHeaders: nil)
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true

        let tlsOptions: NWProtocolTLS.Options?
        if let identity {
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity.nwIdentity)
            tlsOptions = tls
        } else {
            tlsOptions = nil
        }

        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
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
                func resume(_ continuation: CheckedContinuation<Bool, Never>, _ value: Bool) {
                    let shouldResume = lock.withLock { () -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume { continuation.resume(returning: value) }
                }
            }
            let once = Once()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.resume(continuation, true)
                case .failed, .cancelled:
                    once.resume(continuation, false)
                default:
                    break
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
        lock.withLock { state.connections.append(conn) }
        conn.start(queue: queue)
        receiveNext(on: conn)
    }

    private func receiveNext(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            let now = DispatchTime.now().uptimeNanoseconds
            if let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                switch meta.opcode {
                case .binary:
                    if let data {
                        self.record(.binary(data, receivedNs: now))
                    }
                case .text:
                    if let data {
                        self.record(.text(String(decoding: data, as: UTF8.self), receivedNs: now))
                    }
                case .close:
                    conn.cancel()
                    return
                default:
                    break
                }
            }
            if error == nil {
                self.receiveNext(on: conn)
            }
        }
    }

    private func record(_ frame: ReceivedFrame) {
        let toWake = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            state.frames.append(frame)
            let w = state.waiters
            state.waiters.removeAll()
            return w
        }
        toWake.forEach { $0.resume() }
    }

    func headersList() -> [[(String, String)]] {
        lock.withLock { state.capturedHeaders }
    }

    func binaryPayloads() -> [Data] {
        lock.withLock {
            state.frames.compactMap {
                if case .binary(let data, _) = $0 { return data }
                return nil
            }
        }
    }

    func textPayloads() -> [String] {
        lock.withLock {
            state.frames.compactMap {
                if case .text(let text, _) = $0 { return text }
                return nil
            }
        }
    }

    func waitForBinaryCount(_ count: Int) async -> [(Data, UInt64)] {
        let matched = await waitForFrames { frames in
            frames.filter {
                if case .binary = $0 { return true }
                return false
            }.count >= count
        }
        return matched.compactMap {
            if case .binary(let data, let ns) = $0 { return (data, ns) }
            return nil
        }
    }

    func waitForText(_ predicate: @escaping @Sendable (String) -> Bool) async -> [String] {
        let matched = await waitForFrames { frames in
            frames.contains {
                if case .text(let text, _) = $0 { return predicate(text) }
                return false
            }
        }
        return matched.compactMap {
            if case .text(let text, _) = $0 { return text }
            return nil
        }
    }

    private func waitForFrames(until isComplete: ([ReceivedFrame]) -> Bool) async -> [ReceivedFrame] {
        while true {
            let current = lock.withLock { state.frames }
            if isComplete(current) { return current }
            await withCheckedContinuation { continuation in
                lock.withLock {
                    if isComplete(state.frames) {
                        continuation.resume()
                    } else {
                        state.waiters.append(continuation)
                    }
                }
            }
        }
    }

    func sendCloseToAll() {
        let conns = lock.withLock { state.connections }
        for conn in conns {
            let meta = NWProtocolWebSocket.Metadata(opcode: .close)
            meta.closeCode = .protocolCode(.normalClosure)
            let context = NWConnection.ContentContext(identifier: "close", metadata: [meta])
            conn.send(content: nil, contentContext: context, isComplete: true, completion: .contentProcessed { _ in
                conn.cancel()
            })
        }
    }

    func stop() {
        listener.cancel()
        let conns = lock.withLock { () -> [NWConnection] in
            let c = state.connections
            state.connections.removeAll()
            return c
        }
        conns.forEach { $0.cancel() }
    }
}

/// Raw TCP HTTP listener that inspects the exact HTTP request line & headers before either
/// completing a WebSocket 101 handshake or rejecting with a non-101 HTTP status.
private final class RawHTTPUpgradeServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.raw.http.upgrade")
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var receivedRequests: [String] = []
    private var requestWaiters: [CheckedContinuation<Void, Never>] = []

    var port: UInt16? { listener.port?.rawValue }

    init?(rejectWithStatus: Int? = nil) async {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: params, on: .any) else {
            return nil
        }
        self.listener = listener

        let ready = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            final class Once: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                func resume(_ continuation: CheckedContinuation<Bool, Never>, _ value: Bool) {
                    let shouldResume = lock.withLock { () -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume { continuation.resume(returning: value) }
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
                self?.handle(conn, rejectWithStatus: rejectWithStatus)
            }
            listener.start(queue: self.queue)
        }
        guard ready else {
            listener.cancel()
            return nil
        }
    }

    private func handle(_ conn: NWConnection, rejectWithStatus: Int?) {
        lock.withLock { connections.append(conn) }
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self, let data else {
                conn.cancel()
                return
            }
            let raw = String(decoding: data, as: UTF8.self)
            let waiters = self.lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                self.receivedRequests.append(raw)
                let w = self.requestWaiters
                self.requestWaiters.removeAll()
                return w
            }
            waiters.forEach { $0.resume() }

            if let status = rejectWithStatus {
                let response = "HTTP/1.1 \(status) Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in
                    conn.cancel()
                })
                return
            }

            let keyLine = raw
                .split(separator: "\r\n")
                .first { $0.lowercased().hasPrefix("sec-websocket-key:") }
            let key = keyLine?
                .split(separator: ":", maxSplits: 1)
                .dropFirst()
                .first?
                .trimmingCharacters(in: .whitespaces) ?? ""
            let acceptInput = Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8)
            let accept = Data(Insecure.SHA1.hash(data: acceptInput)).base64EncodedString()
            let response = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
            conn.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
        }
    }

    func waitForFirstRequest() async -> String {
        while true {
            if let first = lock.withLock({ receivedRequests.first }) {
                return first
            }
            await withCheckedContinuation { continuation in
                lock.withLock {
                    if !receivedRequests.isEmpty {
                        continuation.resume()
                    } else {
                        requestWaiters.append(continuation)
                    }
                }
            }
        }
    }

    func stop() {
        listener.cancel()
        let conns = lock.withLock { () -> [NWConnection] in
            let c = connections
            connections.removeAll()
            return c
        }
        conns.forEach { $0.cancel() }
    }
}

@Suite(.serialized)
struct WebSocketHIDTransportTests {
    @Test(.timeLimit(.minutes(1)))
    func sendHidKeyEncodesFinishBitInSingleFrame() async throws {
        let server = try #require(await LoopbackWebSocketServer())
        defer { server.stop() }
        let port = try #require(server.port)

        let ws = GLKVMClient.WebSocketClient(
            session: URLSession(configuration: .default),
            request: URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/api/ws?stream=1&events=0")!)
        )
        await ws.connect()

        try await ws.sendHidKey(key: "KeyA", state: true, finish: true)
        try await ws.sendHidKey(key: "KeyB", state: false, finish: true)
        try await ws.sendHidKey(key: "KeyC", state: true, finish: false)
        try await ws.sendHidKey(key: "KeyD", state: false, finish: false)

        let received = await server.waitForBinaryCount(4).map(\.0)
        #expect(received.count == 4)
        #expect(received[0] == Data([0x01, 0x03]) + Data("KeyA".utf8))
        #expect(received[1] == Data([0x01, 0x02]) + Data("KeyB".utf8))
        #expect(received[2] == Data([0x01, 0x01]) + Data("KeyC".utf8))
        #expect(received[3] == Data([0x01, 0x00]) + Data("KeyD".utf8))

        await ws.disconnect()
    }

    @Test(.timeLimit(.minutes(1)))
    func protocolClassSelectionSelectsNWConnectionForDefaultAndEphemeralAndFallbackForCustomURLProtocol() async throws {
        #expect(!GLKVMClient.WebSocketClient.usesCustomURLProtocol(.default))
        #expect(!GLKVMClient.WebSocketClient.usesCustomURLProtocol(.ephemeral))

        let customOnly = URLSessionConfiguration.ephemeral
        customOnly.protocolClasses = [DummyCustomURLProtocol.self]
        #expect(GLKVMClient.WebSocketClient.usesCustomURLProtocol(customOnly))

        let appendedCustom = URLSessionConfiguration.default
        appendedCustom.protocolClasses = (appendedCustom.protocolClasses ?? []) + [DummyCustomURLProtocol.self]
        #expect(GLKVMClient.WebSocketClient.usesCustomURLProtocol(appendedCustom))

        let server = try #require(await LoopbackWebSocketServer())
        defer { server.stop() }
        let port = try #require(server.port)
        let url = URL(string: "ws://127.0.0.1:\(port)/api/ws?stream=1&events=0")!

        let nwDefault = GLKVMClient.WebSocketClient(session: URLSession(configuration: .default), request: URLRequest(url: url))
        await nwDefault.connect()
        #expect(await nwDefault.isUsingNWConnectionTransport)
        await nwDefault.disconnect()

        let nwEphemeral = GLKVMClient.WebSocketClient(session: URLSession(configuration: .ephemeral), request: URLRequest(url: url))
        await nwEphemeral.connect()
        #expect(await nwEphemeral.isUsingNWConnectionTransport)
        await nwEphemeral.disconnect()

        let fallbackClient = GLKVMClient.WebSocketClient(session: URLSession(configuration: customOnly), request: URLRequest(url: url))
        await fallbackClient.connect()
        #expect(await !fallbackClient.isUsingNWConnectionTransport)
        try await fallbackClient.sendHidKey(key: "KeyZ", state: true)
        let received = await server.waitForBinaryCount(1).map(\.0)
        #expect(received.last == Data([0x01, 0x01]) + Data("KeyZ".utf8))
        await fallbackClient.disconnect()
    }

    @Test(.timeLimit(.minutes(1)))
    func tcpNoDelayCookieHeaderAndEventsZeroQueryParam() async throws {
        let url = URL(string: "wss://127.0.0.1:443/api/ws?stream=1&events=0")!
        let params = GLKVMClient.WebSocketClient.makeNWParametersForTesting(
            url: url,
            headers: ["Cookie": "auth_token=abc"]
        )
        let tcpOptions = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options
        #expect(tcpOptions?.noDelay == true)

        let rawServer = try #require(await RawHTTPUpgradeServer())
        defer { rawServer.stop() }
        let port = try #require(rawServer.port)

        // Verify query parameter generation from GLKVMClient.makeWebSocketClient across combinations.
        let baseClient = try GLKVMClient(host: "127.0.0.1", port: 8080, authToken: "cookie-token-42", allowInsecureTLS: false)
        let quietWS = try baseClient.makeWebSocketClient(stream: true, decodeEvents: false)
        #expect(await quietWS.connectionURL?.absoluteString == "ws://127.0.0.1:8080/api/ws?stream=1&events=0")

        let explicitEventsTrue = try baseClient.makeWebSocketClient(stream: true, decodeEvents: false, events: true)
        #expect(await explicitEventsTrue.connectionURL?.absoluteString == "ws://127.0.0.1:8080/api/ws?stream=1")

        let decodeTrue = try baseClient.makeWebSocketClient(stream: false, decodeEvents: true)
        #expect(await decodeTrue.connectionURL?.absoluteString == "ws://127.0.0.1:8080/api/ws?stream=0")

        let explicitEventsFalse = try baseClient.makeWebSocketClient(stream: true, decodeEvents: true, events: false)
        #expect(await explicitEventsFalse.connectionURL?.absoluteString == "ws://127.0.0.1:8080/api/ws?stream=1&events=0")

        var request = URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/api/ws?stream=1&events=0")!)
        request.setValue("auth_token=cookie-token-42", forHTTPHeaderField: "Cookie")
        let ws = GLKVMClient.WebSocketClient(session: URLSession(configuration: .default), request: request)
        await ws.connect()

        let rawRequest = await rawServer.waitForFirstRequest()
        #expect(rawRequest.contains("GET /api/ws?stream=1&events=0 HTTP/1.1"))
        #expect(rawRequest.lowercased().contains("cookie: auth_token=cookie-token-42"))
        await ws.disconnect()
    }

    @Test(.timeLimit(.minutes(1)))
    func non101UpgradeRejectionAndServerCloseFinishEventsStream() async throws {
        let rejectServer = try #require(await RawHTTPUpgradeServer(rejectWithStatus: 403))
        defer { rejectServer.stop() }
        let rejectPort = try #require(rejectServer.port)

        let rejectedWS = GLKVMClient.WebSocketClient(
            session: URLSession(configuration: .default),
            request: URLRequest(url: URL(string: "ws://127.0.0.1:\(rejectPort)/api/ws?stream=1&events=0")!)
        )
        await rejectedWS.connect()
        for await _ in rejectedWS.events {}

        let server = try #require(await LoopbackWebSocketServer())
        defer { server.stop() }
        let port = try #require(server.port)
        let ws = GLKVMClient.WebSocketClient(
            session: URLSession(configuration: .default),
            request: URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/api/ws?stream=1&events=0")!)
        )
        await ws.connect()
        try await ws.sendHidKey(key: "Space", state: true)
        _ = await server.waitForBinaryCount(1)

        server.sendCloseToAll()
        for await _ in ws.events {}
    }

    @Test(.timeLimit(.minutes(1)))
    func idlePingAndDisconnectDrainsPendingSends() async throws {
        let server = try #require(await LoopbackWebSocketServer())
        defer { server.stop() }
        let port = try #require(server.port)

        let ws = GLKVMClient.WebSocketClient(
            session: URLSession(configuration: .default),
            request: URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/api/ws?stream=1&events=0")!)
        )
        await ws.setPingTimingsForTesting(
            interval: .milliseconds(80),
            tolerance: .milliseconds(20),
            idleThresholdNs: 40_000_000
        )
        await ws.connect()

        let texts = await server.waitForText { $0 == #"{"event_type":"ping","event":{}}"# }
        #expect(texts.contains(#"{"event_type":"ping","event":{}}"#))

        await ws.disconnect()
        for await _ in ws.events {}

        await #expect(throws: GLKVMClient.WebSocketClient.WebSocketError.notConnected) {
            try await ws.sendHidKey(key: "KeyA", state: true)
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func wssThreeModeTLSParityPinningAndMismatchRejection() async throws {
        let identityA = try makeSelfSignedIdentity()
        let identityB = try makeSelfSignedIdentity()

        let serverA = try #require(await LoopbackWebSocketServer(identity: identityA))
        defer { serverA.stop() }
        let portA = Int(try #require(serverA.port))

        // Mode 2: wss:// with trustDelegate == nil rejects untrusted self-signed cert.
        let unpinnedClient = try GLKVMClient(host: "127.0.0.1", port: portA, allowInsecureTLS: false)
        let unpinnedWS = try unpinnedClient.makeWebSocketClient(stream: true, decodeEvents: false)
        await unpinnedWS.connect()
        for await _ in unpinnedWS.events {}
        #expect(serverA.binaryPayloads().isEmpty)

        // Mode 3a: wss:// with trustDelegate != nil performs TOFU and delivers HID frames.
        let suite = "Overlook.WSTLS.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let tofuClient = try GLKVMClient(
            host: "127.0.0.1",
            port: portA,
            authToken: "tls-secret",
            allowInsecureTLS: true,
            defaults: defaults
        )
        let tofuWS = try tofuClient.makeWebSocketClient(stream: true, decodeEvents: false)
        await tofuWS.connect()
        try await tofuWS.sendHidKey(key: "Enter", state: true)
        let receivedA = await serverA.waitForBinaryCount(1).map(\.0)
        #expect(receivedA == [Data([0x01, 0x01]) + Data("Enter".utf8)])
        #expect(tofuClient.serverCertificateFingerprint == identityA.leafFingerprint)
        let headersA = serverA.headersList().first ?? []
        #expect(headersA.contains { $0.0.lowercased() == "cookie" && $0.1 == "auth_token=tls-secret" })
        await tofuWS.disconnect()

        // Mode 3b: Pin identityA for 127.0.0.1:portB, then connect to serverB (identityB) -> mismatch!
        let serverB = try #require(await LoopbackWebSocketServer(identity: identityB))
        defer { serverB.stop() }
        let portB = Int(try #require(serverB.port))

        DeviceCertificatePins.setPin(identityA.leafFingerprint, host: "127.0.0.1", port: portB, defaults: defaults)
        let mismatchClient = try GLKVMClient(
            host: "127.0.0.1",
            port: portB,
            authToken: "must-not-send",
            allowInsecureTLS: true,
            defaults: defaults
        )
        let mismatchWS = try mismatchClient.makeWebSocketClient(stream: true, decodeEvents: false)
        await mismatchWS.connect()
        for await _ in mismatchWS.events {}

        #expect(mismatchClient.trustDelegate?.mismatch?.pinnedFingerprint == identityA.leafFingerprint)
        #expect(mismatchClient.trustDelegate?.mismatch?.presentedFingerprint == identityB.leafFingerprint)
        #expect(serverB.headersList().isEmpty)
        #expect(serverB.binaryPayloads().isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func fifoQueueOrdersEnqueueAndAsyncWireBarrier() async throws {
        let server = try #require(await LoopbackWebSocketServer())
        defer { server.stop() }
        let port = try #require(server.port)

        let ws = GLKVMClient.WebSocketClient(
            session: URLSession(configuration: .default),
            request: URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/api/ws?stream=1&events=0")!)
        )
        await ws.connect()

        // Mix synchronous nonisolated enqueues and async wire barrier.
        #expect(ws.enqueueHidMouseMove(toX: 100, toY: -200))
        #expect(ws.enqueueHidMouseButton(button: "left", state: true))
        #expect(ws.enqueueHidKey(key: "KeyA", state: true, finish: true))
        #expect(ws.enqueueHidMouseRelative(deltaX: 5, deltaY: -3, squash: true))
        #expect(ws.enqueueHidMouseWheel(deltaX: 0, deltaY: -2, squash: false))
        #expect(ws.enqueueHidMouseButton(button: "left", state: false))
        try await ws.sendHidKey(key: "F24", state: false)

        let received = await server.waitForBinaryCount(7).map(\.0)
        #expect(received.count == 7)
        #expect(received[0] == Data([0x03, 0x00, 0x64, 0xFF, 0x38]))
        #expect(received[1] == Data([0x02, 0x01]) + Data("left".utf8))
        #expect(received[2] == Data([0x01, 0x03]) + Data("KeyA".utf8))
        #expect(received[3] == Data([0x04, 0x01, 0x05, 0xFD]))
        #expect(received[4] == Data([0x05, 0x00, 0x00, 0xFE]))
        #expect(received[5] == Data([0x02, 0x00]) + Data("left".utf8))
        #expect(received[6] == Data([0x01, 0x00]) + Data("F24".utf8))

        await ws.disconnect()
    }

    @Test
    func hidTransportMetricsComputesPercentilesAndWrapsRingBuffer() {
        let metrics = HIDTransportMetrics(capacity: 4)
        #expect(metrics.snapshot() == .empty)

        for us in [100.0, 200.0, 300.0, 400.0, 500.0, 600.0] {
            metrics.record(microseconds: us)
        }
        let snap = metrics.snapshot()
        #expect(snap.sampleCount == 4)
        #expect(snap.totalRecorded == 6)
        #expect(snap.minMicroseconds == 300.0)
        #expect(snap.p50Microseconds == 400.0)
        #expect(snap.p95Microseconds == 600.0)
        #expect(snap.p99Microseconds == 600.0)
        #expect(snap.maxMicroseconds == 600.0)
        #expect(snap.meanMicroseconds == 450.0)

        metrics.reset()
        #expect(metrics.snapshot() == .empty)
    }

    @Test(.timeLimit(.minutes(1)))
    func loopbackDispatchToWireLatencyBenchmark() async throws {
        let server = try #require(await LoopbackWebSocketServer())
        defer { server.stop() }
        let port = try #require(server.port)

        let metrics = HIDTransportMetrics(capacity: 2048)
        let ws = GLKVMClient.WebSocketClient(
            session: URLSession(configuration: .default),
            request: URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/api/ws?stream=1&events=0")!),
            metrics: metrics
        )
        await ws.connect()

        // Warm up handshake before timing dispatch-to-wire.
        try await ws.sendHidKey(key: "F24", state: false)
        _ = await server.waitForBinaryCount(1)
        metrics.reset()

        // 1. Paced single-frame dispatch-to-wire latency (200 key/click frames with wire barrier per pair).
        for i in 0..<100 {
            let key = (i % 2 == 0) ? "KeyA" : "KeyB"
            #expect(ws.enqueueHidKey(key: key, state: true))
            try await ws.sendHidKey(key: key, state: false)
        }
        let pacedSnap = metrics.snapshot()
        #expect(pacedSnap.sampleCount == 200)
        #expect(pacedSnap.p99Microseconds < 10_000.0)
        print(
            String(
                format: "[M1 Benchmark - Paced] frames=%d dispatchToWire(us): p50=%.1f p95=%.1f p99=%.1f max=%.1f",
                pacedSnap.sampleCount,
                pacedSnap.p50Microseconds,
                pacedSnap.p95Microseconds,
                pacedSnap.p99Microseconds,
                pacedSnap.maxMicroseconds
            )
        )

        metrics.reset()

        // 2. Burst throughput (400 key frames + 100 moves + 20 clicks).
        let keyPairs = 200
        let startNs = DispatchTime.now().uptimeNanoseconds
        for i in 0..<keyPairs {
            let key = (i % 2 == 0) ? "KeyA" : "KeyB"
            #expect(ws.enqueueHidKey(key: key, state: true))
            #expect(ws.enqueueHidKey(key: key, state: false))
        }
        for i in 0..<100 {
            #expect(ws.enqueueHidMouseMove(toX: i * 100, toY: -i * 100))
            if i % 10 == 0 {
                #expect(ws.enqueueHidMouseButton(button: "left", state: true))
                #expect(ws.enqueueHidMouseButton(button: "left", state: false))
            }
        }
        try await ws.sendHidKey(key: "F24", state: false)
        let totalElapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000.0

        let expectedFrames = 1 + 200 + (keyPairs * 2) + 100 + 20 + 1
        let received = await server.waitForBinaryCount(expectedFrames)
        #expect(received.count == expectedFrames)

        let snap = metrics.snapshot()
        #expect(snap.sampleCount == (keyPairs * 2) + 100 + 20 + 1)
        #expect(snap.p99Microseconds < 50_000.0)
        print(
            String(
                format: "[M1 Benchmark - Burst] frames=%d total=%.2fms dispatchToWire(us): p50=%.1f p95=%.1f p99=%.1f max=%.1f",
                snap.sampleCount,
                totalElapsedMs,
                snap.p50Microseconds,
                snap.p95Microseconds,
                snap.p99Microseconds,
                snap.maxMicroseconds
            )
        )

        await ws.disconnect()
    }
}
