import Foundation
#if canImport(WebRTC) || canImport(LiveKitWebRTC)
#if canImport(WebRTC)
@preconcurrency import WebRTC
#else
@preconcurrency import LiveKitWebRTC
#endif
import OverlookDevice

private final class SendTaskBox: @unchecked Sendable {
    var task: Task<Void, Never>?
}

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
    func requestJanus(_ message: [String: Any], isAudioAttach: Bool = false) async throws -> [String: Any] {
        guard !Task.isCancelled else { throw CancellationError() }
        guard let socket = webSocketTask, let id = message["transaction"] as? String,
              let data = try? JSONSerialization.data(withJSONObject: message),
              let text = String(data: data, encoding: .utf8) else { throw WebRTCError.signalingConnectionLost }

        if isAudioAttach {
            pendingAudioAttachTransactions.insert(id)
        }

        let sendBox = SendTaskBox()
        let timeout = Task { @MainActor [weak self] in
            try await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            self?.janusWaiters.removeValue(forKey: id)?.resume(throwing: URLError(.timedOut))
        }
        defer {
            timeout.cancel()
            sendBox.task?.cancel()
            if let leaked = janusWaiters.removeValue(forKey: id) {
                leaked.resume(throwing: CancellationError())
            }
        }
        let payload: SendableBox<[String: Any]> = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    if isAudioAttach {
                        pendingAudioAttachTransactions.remove(id)
                    }
                    continuation.resume(throwing: CancellationError())
                    return
                }
                janusWaiters[id] = continuation
                let sendTask = Task { @MainActor [weak self] in
                    do {
                        guard let self, self.webSocketTask === socket else {
                            self?.janusWaiters.removeValue(forKey: id)?.resume(throwing: WebRTCError.signalingConnectionLost)
                            return
                        }
                        try await socket.send(.string(text))
                    } catch {
                        if isAudioAttach {
                            self?.pendingAudioAttachTransactions.remove(id)
                        }
                        self?.janusWaiters.removeValue(forKey: id)?.resume(throwing: error)
                    }
                }
                sendBox.task = sendTask
            }
        } onCancel: {
            timeout.cancel()
            sendBox.task?.cancel()
            Task { @MainActor [weak self] in
                self?.janusWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
        if isAudioAttach {
            pendingAudioAttachTransactions.remove(id)
        }
        return payload.value
    }

    func sendJanusDetach(sessionId: Int, handleId: Int) async {
        try? await sendJanusMessage([
            "janus": "detach",
            "transaction": makeJanusTransaction(),
            "session_id": sessionId,
            "handle_id": handleId,
        ])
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
        pendingAudioAttachTransactions.removeAll()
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
        if let transaction = message["transaction"] as? String {
            if let waiter = janusWaiters.removeValue(forKey: transaction) {
                pendingAudioAttachTransactions.remove(transaction)
                waiter.resume(returning: SendableBox(value: message))
                return
            }
            if pendingAudioAttachTransactions.remove(transaction) != nil {
                if let attachData = message["data"] as? [String: Any],
                   let orphanedHandleId = attachData["id"] as? Int,
                   let sessionId = janusSessionId {
                    Task { @MainActor [weak self] in
                        await self?.sendJanusDetach(sessionId: sessionId, handleId: orphanedHandleId)
                    }
                }
                return
            }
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
        let isAudioHandle: Bool
        if let senderHandleId, senderHandleId == janusAudioHandleId {
            peerConnection = audioPeerConnection
            handleId = janusAudioHandleId
            isAudioHandle = true
        } else {
            peerConnection = self.peerConnection
            handleId = videoHandleId
            isAudioHandle = false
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
            if isAudioHandle {
                if peerConnection === self.audioPeerConnection {
                    audioFailed(error)
                }
            } else if peerConnection === self.peerConnection {
                let failureMessage = WebRTCError.connectFailureMessage(for: error)
                let reason = "Connect failed: \(String(describing: error))"
                if !hasEverConnectedToStream {
                    disconnect()
                    lastDisconnectReason = reason
                    connectFailureMessage = failureMessage
                } else {
                    setIfChanged(\.isConnecting, to: false)
                    setIfChanged(\.lastDisconnectReason, to: reason)
                }
            }
            return
        }

        // Create and send answer
        await createAndSendAnswer(peerConnection: peerConnection, handleId: handleId)
    }

    private func createAndSendAnswer(peerConnection: RTCPeerConnection, handleId: Int) async {
        let isAudioHandle = (peerConnection === self.audioPeerConnection)
        if isAudioHandle {
            let targetDirection: RTCRtpTransceiverDirection
            switch (audioEnabled, micEnabled) {
            case (true, true):
                targetDirection = .sendRecv
            case (false, true):
                targetDirection = .sendOnly
            case (true, false):
                targetDirection = .recvOnly
            case (false, false):
                targetDirection = .inactive
            }
            for transceiver in peerConnection.transceivers where transceiver.mediaType == .audio && !transceiver.isStopped {
                var dirError: NSError?
                transceiver.setDirection(targetDirection, error: &dirError)
                if let dirError {
                    print("Failed to set audio transceiver direction: \(dirError)")
                }
            }
        }

        do {
            let rawAnswer = try await peerConnection.answer(
                for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
            )
            let sessionDescription: RTCSessionDescription
            if isAudioHandle {
                let tunedSDP = Self.tunedAudioAnswerSDP(
                    rawAnswer.sdp,
                    stereoPlayback: audioEnabled,
                    lowLatencyPtimeMs: 10
                )
                sessionDescription = RTCSessionDescription(type: rawAnswer.type, sdp: tunedSDP)
            } else {
                sessionDescription = rawAnswer
            }
            try await peerConnection.setLocalDescription(sessionDescription)
            if isAudioHandle {
                configureLocalAudioSenderParameters()
            }
        } catch {
            print("Failed to create/send answer: \(error)")
            if isAudioHandle, peerConnection === self.audioPeerConnection {
                audioFailed(error)
            }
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
            if isAudioHandle, peerConnection === self.audioPeerConnection {
                audioFailed(error)
            }
        }
    }

    public nonisolated static func tunedAudioAnswerSDP(
        _ sdp: String,
        stereoPlayback: Bool,
        lowLatencyPtimeMs: Int = 10
    ) -> String {
        let separator = sdp.contains("\r\n") ? "\r\n" : "\n"
        let hasTrailingNewline = sdp.hasSuffix("\n")
        var lines = sdp.components(separatedBy: separator)
        if hasTrailingNewline, lines.last?.isEmpty == true {
            lines.removeLast()
        }

        let clampedPtime = max(5, lowLatencyPtimeMs)
        let stereoValue = stereoPlayback ? "1" : "0"

        var opusPayloadTypes: [String] = []
        var inAudioSection = false
        for line in lines {
            if line.hasPrefix("m=") {
                inAudioSection = line.hasPrefix("m=audio ")
                continue
            }
            guard inAudioSection, line.hasPrefix("a=rtpmap:") else { continue }
            let rest = line.dropFirst("a=rtpmap:".count)
            let parts = rest.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard parts.count == 2 else { continue }
            let payloadType = String(parts[0])
            let codecDesc = parts[1].lowercased()
            if codecDesc.hasPrefix("opus/48000") || codecDesc == "opus" {
                opusPayloadTypes.append(payloadType)
            }
        }

        guard !opusPayloadTypes.isEmpty else { return sdp }

        var tunedFmtpLines = Set<String>()
        for index in lines.indices {
            let line = lines[index]
            guard line.hasPrefix("a=fmtp:") else { continue }
            let rest = line.dropFirst("a=fmtp:".count)
            let parts = rest.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            guard let ptSub = parts.first else { continue }
            let payloadType = String(ptSub)
            guard opusPayloadTypes.contains(payloadType) else { continue }

            let existingParams = parts.count == 2 ? String(parts[1]) : ""
            lines[index] = "a=fmtp:\(payloadType) \(mergedOpusFmtpParams(existingParams, stereoValue: stereoValue, ptimeMs: clampedPtime))"
            tunedFmtpLines.insert(payloadType)
        }

        for payloadType in opusPayloadTypes where !tunedFmtpLines.contains(payloadType) {
            let rtpmapPrefix = "a=rtpmap:\(payloadType) "
            if let insertIdx = lines.firstIndex(where: { $0.hasPrefix(rtpmapPrefix) }) {
                let fmtpLine = "a=fmtp:\(payloadType) \(mergedOpusFmtpParams("", stereoValue: stereoValue, ptimeMs: clampedPtime))"
                lines.insert(fmtpLine, at: insertIdx + 1)
            }
        }

        var result = lines.joined(separator: separator)
        if hasTrailingNewline {
            result += separator
        }
        return result
    }

    private nonisolated static func mergedOpusFmtpParams(
        _ existing: String,
        stereoValue: String,
        ptimeMs: Int
    ) -> String {
        var orderedKeys: [String] = []
        var values: [String: String] = [:]

        for rawToken in existing.split(separator: ";") {
            let token = rawToken.trimmingCharacters(in: .whitespaces)
            guard !token.isEmpty else { continue }
            if let eqIdx = token.firstIndex(of: "=") {
                let key = String(token[..<eqIdx]).trimmingCharacters(in: .whitespaces)
                let val = String(token[token.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)
                if values[key] == nil {
                    orderedKeys.append(key)
                }
                values[key] = val
            } else {
                if values[token] == nil {
                    orderedKeys.append(token)
                }
                values[token] = ""
            }
        }

        let enforced: [(String, String)] = [
            ("minptime", "\(ptimeMs)"),
            ("useinbandfec", "1"),
            ("usedtx", "0"),
            ("stereo", stereoValue),
            ("sprop-stereo", "0"),
        ]
        for (key, val) in enforced {
            if values[key] == nil {
                orderedKeys.append(key)
            }
            values[key] = val
        }

        return orderedKeys.compactMap { key in
            guard let val = values[key] else { return nil }
            return val.isEmpty ? key : "\(key)=\(val)"
        }.joined(separator: ";")
    }
}
#endif
