#if os(macOS)
import Foundation
import Network
import OverlookDevice
import Security
import Synchronization
import Testing
@testable import OverlookStreaming
@preconcurrency import WebRTC

private struct RegressionTLSIdentity: @unchecked Sendable {
    let nwIdentity: sec_identity_t
}

private func makeRegressionTLSIdentity() throws -> RegressionTLSIdentity {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("overlook-reg-test-\(UUID().uuidString)")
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
        try #require(process.terminationStatus == 0)
    }

    try runOpenSSL([
        "req", "-x509", "-newkey", "rsa:2048",
        "-keyout", keyPath, "-out", certPath,
        "-days", "1", "-nodes", "-subj", "/CN=127.0.0.1",
    ])
    try runOpenSSL([
        "pkcs12", "-export", "-out", p12Path,
        "-inkey", keyPath, "-in", certPath,
        "-passout", "pass:testpass",
    ])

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
    return RegressionTLSIdentity(nwIdentity: nwIdentity)
}

private final class DelayedOfferJanusServer: NSObject, RTCPeerConnectionDelegate, @unchecked Sendable {
    private final class StateBox: @unchecked Sendable {
        let lock = NSLock()
        var connections: [NWConnection] = []
        var nextHandleID = 200
        var videoHandleID: Int?
        var audioHandleID: Int?
        var videoPeer: RTCPeerConnection?
        var audioPeer: RTCPeerConnection?
        var pendingVideoOffer: (@Sendable () -> Void)?
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "overlook.regression.janus")
    private let state = StateBox()
    private let factory: RTCPeerConnectionFactory

    var port: UInt16? { listener.port?.rawValue }

    init?(identity: RegressionTLSIdentity) async {
        RTCInitializeSSL()
        self.factory = RTCPeerConnectionFactory()

        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        wsOptions.setClientRequestHandler(queue) { _, _ in
            NWProtocolWebSocket.Response(status: .accept, subprotocol: "janus-protocol", additionalHeaders: nil)
        }

        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, identity.nwIdentity)

        let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        params.allowLocalEndpointReuse = true

        guard let listener = try? NWListener(using: params, on: .any) else { return nil }
        self.listener = listener
        super.init()

        let ready = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let resumed = Mutex(false)
            listener.stateUpdateHandler = { state in
                let first: Bool
                switch state {
                case .ready:
                    first = resumed.withLock { guard !$0 else { return false }; $0 = true; return true }
                    if first { continuation.resume(returning: true) }
                case .failed, .cancelled:
                    first = resumed.withLock { guard !$0 else { return false }; $0 = true; return true }
                    if first { continuation.resume(returning: false) }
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

    func releaseVideoOffer() {
        let action = state.lock.withLock { () -> (@Sendable () -> Void)? in
            let a = state.pendingVideoOffer
            state.pendingVideoOffer = nil
            return a
        }
        action?()
    }

    func stop() {
        listener.cancel()
        let (conns, vPeer, aPeer) = state.lock.withLock { () -> ([NWConnection], RTCPeerConnection?, RTCPeerConnection?) in
            let c = state.connections
            state.connections.removeAll()
            let v = state.videoPeer
            let a = state.audioPeer
            state.videoPeer = nil
            state.audioPeer = nil
            return (c, v, a)
        }
        conns.forEach { $0.cancel() }
        vPeer?.close()
        aPeer?.close()
    }

    private func accept(_ conn: NWConnection) {
        state.lock.withLock { state.connections.append(conn) }
        conn.start(queue: queue)
        receiveNext(on: conn)
    }

    private func sendJSON(_ object: [String: Any], on conn: NWConnection) {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        let meta = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "janus", metadata: [meta])
        conn.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    private func receiveNext(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            if let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                if meta.opcode == .close {
                    conn.cancel()
                    return
                }
                if meta.opcode == .text, let data {
                    self.handleClientJSON(data, on: conn)
                }
            }
            if error == nil {
                self.receiveNext(on: conn)
            }
        }
    }

    private func handleClientJSON(_ data: Data, on conn: NWConnection) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let janus = json["janus"] as? String else { return }
        let tx = json["transaction"] as? String ?? ""

        switch janus {
        case "create":
            sendJSON(["janus": "success", "transaction": tx, "data": ["id": 100]], on: conn)

        case "attach":
            let handleID = state.lock.withLock { () -> Int in
                let hid = state.nextHandleID
                state.nextHandleID += 1
                if state.videoHandleID == nil {
                    state.videoHandleID = hid
                } else {
                    state.audioHandleID = hid
                }
                return hid
            }
            sendJSON(["janus": "success", "transaction": tx, "data": ["id": handleID]], on: conn)

        case "message":
            let handleID = json["handle_id"] as? Int ?? 0
            let body = json["body"] as? [String: Any]
            let request = body?["request"] as? String
            let isVideo = state.lock.withLock { state.videoHandleID == handleID }

            if request == "watch" {
                sendJSON(["janus": "ack", "transaction": tx], on: conn)
                if isVideo {
                    state.lock.withLock {
                        state.pendingVideoOffer = { [weak self] in
                            self?.sendRealOffer(isAudio: false, handleID: handleID, on: conn)
                        }
                    }
                } else {
                    sendRealOffer(isAudio: true, handleID: handleID, on: conn)
                }
            } else if request == "start", let jsep = json["jsep"] as? [String: Any], let sdp = jsep["sdp"] as? String {
                sendJSON(["janus": "ack", "transaction": tx], on: conn)
                let pc = state.lock.withLock { isVideo ? state.videoPeer : state.audioPeer }
                pc?.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: sdp)) { _ in }
            }

        case "trickle":
            let handleID = json["handle_id"] as? Int ?? 0
            let isVideo = state.lock.withLock { state.videoHandleID == handleID }
            guard let candidateObj = json["candidate"] as? [String: Any],
                  (candidateObj["completed"] as? Bool) != true,
                  let sdp = candidateObj["candidate"] as? String else { return }
            let mid = candidateObj["sdpMid"] as? String
            let mLine = Int32((candidateObj["sdpMLineIndex"] as? Int) ?? 0)
            let ice = RTCIceCandidate(sdp: sdp, sdpMLineIndex: mLine, sdpMid: mid)
            let pc = state.lock.withLock { isVideo ? state.videoPeer : state.audioPeer }
            pc?.add(ice) { _ in }

        default:
            break
        }
    }

    private func sendRealOffer(isAudio: Bool, handleID: Int, on conn: NWConnection) {
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: self) else { return }

        if isAudio {
            let source = factory.audioSource(with: constraints)
            let track = factory.audioTrack(with: source, trackId: "srv-audio-\(handleID)")
            _ = pc.add(track, streamIds: ["srv"])
            state.lock.withLock { state.audioPeer = pc }
        } else {
            let source = factory.videoSource()
            let track = factory.videoTrack(with: source, trackId: "srv-video-\(handleID)")
            _ = pc.add(track, streamIds: ["srv"])
            state.lock.withLock { state.videoPeer = pc }
        }

        pc.offer(for: constraints) { [weak self] offer, _ in
            guard let self, let offer else { return }
            pc.setLocalDescription(offer) { [weak self] _ in
                guard let self else { return }
                self.sendJSON([
                    "janus": "event",
                    "sender": handleID,
                    "jsep": ["type": "offer", "sdp": offer.sdp],
                ], on: conn)
            }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        let (conn, handleID) = state.lock.withLock { () -> (NWConnection?, Int?) in
            if state.audioPeer === peerConnection {
                return (state.connections.last, state.audioHandleID)
            }
            if state.videoPeer === peerConnection {
                return (state.connections.last, state.videoHandleID)
            }
            return (nil, nil)
        }
        guard let conn, let handleID else { return }
        sendJSON([
            "janus": "trickle",
            "sender": handleID,
            "candidate": [
                "candidate": candidate.sdp,
                "sdpMid": candidate.sdpMid ?? "0",
                "sdpMLineIndex": Int(candidate.sdpMLineIndex),
            ],
        ], on: conn)
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
}

@Suite(.serialized)
struct AudioPipelineRegressionTests {
    @MainActor
    private func waitUntil(timeout: Duration = .seconds(5), _ condition: @escaping () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    @Test(.timeLimit(.minutes(1)))
    @MainActor
    func setAudioWhileConnectingBeforeIceConnectedIsNotDropped() async throws {
        let identity = try makeRegressionTLSIdentity()
        let server = try #require(await DelayedOfferJanusServer(identity: identity))
        defer { server.stop() }
        let port = Int(try #require(server.port))

        let suite = "Overlook.SetAudioConnecting.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let device = KVMDevice(id: "connecting-audio", name: "Connecting", host: "127.0.0.1", port: port, type: .glinetComet, authToken: "", capabilities: [])
        let rtc = WebRTCManager(audioDefaults: defaults, requestMicrophoneAccess: { true })
        defer { rtc.disconnect(endingSession: true) }

        try await rtc.connect(to: device)
        #expect(rtc.isConnecting)
        #expect(!rtc.isConnected)

        await rtc.setAudio(microphone: false, enabled: true, for: device)
        server.releaseVideoOffer()

        let settled = await waitUntil {
            rtc.isConnected && rtc.audioEnabled && rtc.audioPeerConnection != nil
        }
        #expect(settled)
    }
}
#endif
