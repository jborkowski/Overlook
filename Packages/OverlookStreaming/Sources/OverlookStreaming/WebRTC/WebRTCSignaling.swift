import Foundation
#if canImport(WebRTC) || canImport(LiveKitWebRTC)
#if canImport(WebRTC)
@preconcurrency import WebRTC
#else
@preconcurrency import LiveKitWebRTC
#endif
import OverlookDevice

extension WebRTCManager {
    func connectToSignalingServer(device: KVMDevice) async throws {
        guard let rawURL = URL(string: device.webRTCURL) else {
            throw WebRTCError.invalidSignalingURL
        }

        let url = normalizedWebSocketURL(rawURL)
        print("WebRTC signaling connect: \(url.absoluteString)")

        let config = URLSessionConfiguration.default
        // Checks the device's certificate against its pin before the token cookie is sent.
        let trustDelegate = DeviceTLSDelegate(host: device.host, port: device.port)
        signalingSession?.invalidateAndCancel()
        signalingSession = nil
        let session = URLSession(configuration: config, delegate: trustDelegate, delegateQueue: nil)
        signalingSession = session

        var request = URLRequest(url: url)
        if !device.authToken.isEmpty {
            request.setValue("auth_token=\(device.authToken)", forHTTPHeaderField: "Cookie")
        }
        request.setValue(device.originURL, forHTTPHeaderField: "Origin")
        request.setValue("janus-protocol", forHTTPHeaderField: "Sec-WebSocket-Protocol")

        let socket = session.webSocketTask(with: request)
        webSocketTask = socket
        socket.resume()
        Task { [weak self] in
            while true {
                guard self?.webSocketTask === socket else { return }
                do {
                    let message = try await socket.receive()
                    guard let self, self.webSocketTask === socket else { return }
                    await self.handleSignalingMessage(message)
                } catch {
                    guard let self, self.webSocketTask === socket else { return }
                    self.handleSignalingReceiveError(error)
                    return
                }
            }
        }

        // Janus session setup
        let createTransaction = makeJanusTransaction()
        let createResponse: [String: Any]
        do {
            createResponse = try await requestJanus([
                "janus": "create",
                "transaction": createTransaction,
            ])
        } catch {
            if let mismatch = trustDelegate.mismatch {
                throw mismatch
            }
            // The first send fails if the WebSocket handshake was refused; report the HTTP status then.
            if let response = webSocketTask?.response as? HTTPURLResponse, response.statusCode != 101 {
                throw WebRTCError.signalingRejected(statusCode: response.statusCode)
            }
            throw error
        }
        guard socket === webSocketTask else { throw CancellationError() }
        guard let data = createResponse["data"] as? [String: Any],
              let sessionId = data["id"] as? Int else {
            throw WebRTCError.signalingConnectionLost
        }
        janusSessionId = sessionId

        let attachTransaction = makeJanusTransaction()
        let attachResponse = try await requestJanus([
            "janus": "attach",
            "plugin": "janus.plugin.ustreamer",
            "opaque_id": "oid-\(UUID().uuidString)",
            "transaction": attachTransaction,
            "session_id": sessionId,
        ])

        guard socket === webSocketTask else { throw CancellationError() }
        guard let attachData = attachResponse["data"] as? [String: Any],
              let handleId = attachData["id"] as? Int else {
            throw WebRTCError.signalingConnectionLost
        }
        janusHandleId = handleId

        // Video handle always requests video-only to avoid A/V sync causing video buffering.
        let watchTransaction = makeJanusTransaction()
        try await sendJanusMessage([
            "janus": "message",
            "body": [
                "request": "watch",
                "params": [
                    "orientation": 0,
                    "audio": false,
                    "video": true,
                    "mic": false,
                    "camera": false,
                ],
            ],
            "transaction": watchTransaction,
            "session_id": sessionId,
            "handle_id": handleId,
        ])

        guard socket === webSocketTask else { throw CancellationError() }
        if preferredAudio.playback || preferredAudio.microphone {
            updatingAudio = true
            defer { if socket === webSocketTask { updatingAudio = false } }
            do {
                try await configureAudio(for: device)
            } catch {
                guard socket === webSocketTask else { throw CancellationError() }
                audioFailed(error)
            }
        }
        guard socket === webSocketTask else { throw CancellationError() }
        startJanusKeepAlive()
    }

    private func startJanusKeepAlive() {
        janusKeepAliveTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 25.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                do {
                    try await self.sendJanusKeepAlive()
                } catch {
                    // Ignore keepalive errors, next user action will reconnect
                }
            }
        }
        timer.tolerance = 5.0
        janusKeepAliveTimer = timer
    }

    private func sendJanusKeepAlive() async throws {
        guard let sessionId = janusSessionId else { return }
        try await sendJanusMessage([
            "janus": "keepalive",
            "session_id": sessionId,
            "transaction": makeJanusTransaction(),
        ])
    }

    func janusHandleID(for peerConnection: RTCPeerConnection) -> Int? {
        if let audioPC = audioPeerConnection, peerConnection === audioPC {
            return janusAudioHandleId
        }
        if let videoPC = self.peerConnection, peerConnection === videoPC {
            return janusHandleId
        }
        return nil
    }

    func sendJanusTrickleCandidate(sdp: String, sdpMid: String?, sdpMLineIndex: Int32, handleId: Int) async throws {
        guard let sessionId = janusSessionId else {
            return
        }

        try await sendJanusMessage([
            "janus": "trickle",
            "candidate": [
                "candidate": sdp,
                "sdpMid": sdpMid ?? "0",
                "sdpMLineIndex": Int(sdpMLineIndex),
            ],
            "transaction": makeJanusTransaction(),
            "session_id": sessionId,
            "handle_id": handleId,
        ])
    }

    func sendJanusTrickleCompleted(handleId: Int) async throws {
        guard let sessionId = janusSessionId else {
            return
        }

        try await sendJanusMessage([
            "janus": "trickle",
            "candidate": ["completed": true],
            "transaction": makeJanusTransaction(),
            "session_id": sessionId,
            "handle_id": handleId,
        ])
    }

    func makeJanusTransaction() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    // Register the reply before sending. A fast local KVM can answer during the send.
    func requestJanus(_ message: [String: Any]) async throws -> [String: Any] {
        guard !Task.isCancelled else { throw CancellationError() }
        guard let socket = webSocketTask, let id = message["transaction"] as? String,
              let data = try? JSONSerialization.data(withJSONObject: message),
              let text = String(data: data, encoding: .utf8) else { throw WebRTCError.signalingConnectionLost }
        let timeout = Task { @MainActor [weak self] in
            try await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            self?.janusWaiters.removeValue(forKey: id)?.resume(throwing: URLError(.timedOut))
        }
        defer { timeout.cancel() }
        let payload: SendableBox<[String: Any]> = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                janusWaiters[id] = continuation
                Task { @MainActor [weak self] in
                    do { try await socket.send(.string(text)) }
                    catch { self?.janusWaiters.removeValue(forKey: id)?.resume(throwing: error) }
                }
            }
        } onCancel: {
            timeout.cancel()
            Task { @MainActor [weak self] in
                self?.janusWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
        return payload.value
    }

    func sendJanusMessage(_ message: [String: Any]) async throws {
        guard let webSocketTask = webSocketTask,
              let data = try? JSONSerialization.data(withJSONObject: message),
              let text = String(data: data, encoding: .utf8) else {
            throw WebRTCError.signalingConnectionLost
        }
        try await webSocketTask.send(.string(text))
    }

    private func normalizedWebSocketURL(_ url: URL) -> URL {
        guard var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url
        }

        if comps.scheme == "https" {
            comps.scheme = "wss"
        } else if comps.scheme == "http" {
            comps.scheme = "ws"
        } else if comps.scheme == nil {
            comps.scheme = "wss"
        }

        return comps.url ?? url
    }

    private func handleSignalingReceiveError(_ error: Error) {
        signalingLost = true
        let pending = janusWaiters
        janusWaiters.removeAll()
        for waiter in pending.values { waiter.resume(throwing: error) }
        print("WebSocket receive error: \(error)")
        isConnecting = false
        if isConnected || hasEverConnectedToStream || lastDisconnectReason == nil {
            lastDisconnectReason = "Signaling connection lost"
        }
    }

    private func handleSignalingMessage(_ message: URLSessionWebSocketTask.Message) async {
        switch message {
        case .string(let string):
            guard let data = string.data(using: .utf8),
                  let signalingMessage = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return
            }

            await handleJanusMessage(signalingMessage)

        case .data(let data):
            guard let signalingMessage = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return
            }

            await handleJanusMessage(signalingMessage)

        @unknown default:
            break
        }
    }

    private func handleJanusMessage(_ message: [String: Any]) async {
        if let transaction = message["transaction"] as? String,
           let waiter = janusWaiters.removeValue(forKey: transaction) {
            waiter.resume(returning: SendableBox(value: message))
            return
        }

        guard let janusType = message["janus"] as? String else { return }
        if let sender = message["sender"] as? Int, sender != janusHandleId && sender != janusAudioHandleId { return }
        if let sender = message["sender"] as? Int, sender == janusAudioHandleId {
            let plugin = (message["plugindata"] as? [String: Any])?["data"] as? [String: Any]
            if janusType == "error" || plugin?["error"] != nil {
                audioFailed(WebRTCError.signalingConnectionLost)
                return
            }
        }
        if janusType == "trickle" {
            guard let candidateObj = message["candidate"] as? [String: Any],
                  let candidateString = candidateObj["candidate"] as? String,
                  let videoPeerConnection = peerConnection else {
                return
            }

            let senderHandleId = message["sender"] as? Int
            let peerConnection: RTCPeerConnection
            if let senderHandleId, senderHandleId == janusAudioHandleId, let audioPeerConnection {
                peerConnection = audioPeerConnection
            } else {
                peerConnection = videoPeerConnection
            }

            if (candidateObj["completed"] as? Bool) == true {
                return
            }

            let sdpMid = candidateObj["sdpMid"] as? String
            let sdpMLineIndex: Int32
            if let idx32 = candidateObj["sdpMLineIndex"] as? Int32 {
                sdpMLineIndex = idx32
            } else if let idx = candidateObj["sdpMLineIndex"] as? Int {
                sdpMLineIndex = Int32(idx)
            } else {
                sdpMLineIndex = 0
            }
            let iceCandidate = RTCIceCandidate(sdp: candidateString, sdpMLineIndex: sdpMLineIndex, sdpMid: sdpMid)
            try? await peerConnection.add(iceCandidate)
            return
        }

        if janusType != "event" { return }

        let senderHandleId = message["sender"] as? Int
        guard let jsep = message["jsep"] as? [String: Any],
              let jsepType = jsep["type"] as? String,
              jsepType == "offer",
              let sdpString = jsep["sdp"] as? String else {
            return
        }

        await handleOfferSDP(sdpString, senderHandleId: senderHandleId)
    }

    private func handleOfferSDP(_ sdpString: String, senderHandleId: Int?) async {
        guard let videoHandleId = janusHandleId else { return }

        let peerConnection: RTCPeerConnection?
        let handleId: Int?
        if let senderHandleId, senderHandleId == janusAudioHandleId {
            peerConnection = audioPeerConnection
            handleId = janusAudioHandleId
        } else {
            peerConnection = self.peerConnection
            handleId = videoHandleId
        }

        guard let peerConnection, let handleId else { return }

        let sessionDescription = RTCSessionDescription(
            type: .offer,
            sdp: sdpString
        )

        do {
            try await peerConnection.setRemoteDescription(sessionDescription)
        } catch {
            print("Failed to set remote description: \(error)")
        }

        // Create and send answer
        await createAndSendAnswer(peerConnection: peerConnection, handleId: handleId)
    }

    private func createAndSendAnswer(peerConnection: RTCPeerConnection, handleId: Int) async {
        do {
            let sessionDescription = try await peerConnection.answer(
                for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
            )
            try await peerConnection.setLocalDescription(sessionDescription)
        } catch {
            print("Failed to create/send answer: \(error)")
            return
        }

        // Send answer to Janus
        guard peerConnection === self.peerConnection || peerConnection === self.audioPeerConnection,
              let localDescription = peerConnection.localDescription,
              let sessionId = janusSessionId else {
            return
        }

        let startTransaction = makeJanusTransaction()
        do {
            try await sendJanusMessage([
                "janus": "message",
                "body": ["request": "start"],
                "transaction": startTransaction,
                "session_id": sessionId,
                "handle_id": handleId,
                "jsep": [
                    "type": "answer",
                    "sdp": localDescription.sdp,
                ],
            ])
        } catch {
            print("Failed to send Janus answer: \(error)")
        }
    }
}
#endif
