import Foundation
import OSLog
import OverlookFoundation
import Synchronization

let glkvmLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "me.thebo.Overlook", category: "glkvm")

public typealias GLKVMJSONObject = [String: JSONValue]

public struct GLKVMResponse<Result: Decodable>: Decodable {
    public let ok: Bool
    public let result: Result
}

extension GLKVMResponse: Sendable where Result: Sendable {}

public struct GLKVMEmptyResult: Decodable, Sendable {}

public struct GLKVMWebSocketEvent: Decodable, Hashable, Sendable {
    public let eventType: String
    public let event: JSONValue?

    public enum CodingKeys: String, CodingKey {
        case eventType = "event_type"
        case event
    }

    public init(eventType: String, event: JSONValue?) {
        self.eventType = eventType
        self.event = event
    }
}

public struct GLKVMWebSocketSend: Encodable, Sendable {
    public let eventType: String
    public let event: JSONValue

    public enum CodingKeys: String, CodingKey {
        case eventType = "event_type"
        case event
    }

    public init(eventType: String, event: JSONValue) {
        self.eventType = eventType
        self.event = event
    }
}

func jsonValue(in object: GLKVMJSONObject?, path: String...) -> JSONValue? {
    var current = object
    for (index, key) in path.enumerated() {
        guard let value = current?[key] else { return nil }
        if index == path.count - 1 {
            return value
        }
        current = value.objectValue
    }
    return nil
}

extension JSONValue {
    var objectValue: GLKVMJSONObject? {
        guard case .object(let object) = self else { return nil }
        return object
    }

    var arrayValue: [JSONValue]? {
        guard case .array(let array) = self else { return nil }
        return array
    }

    var boolValue: Bool? {
        guard case .bool(let flag) = self else { return nil }
        return flag
    }

    var flexibleBoolValue: Bool? {
        switch self {
        case .bool(let flag):
            return flag
        case .int(let value):
            return value != 0
        case .double(let value) where value.isFinite:
            return value != 0
        case .string(let text):
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes":
                return true
            case "false", "0", "no":
                return false
            default:
                return nil
            }
        default:
            return nil
        }
    }

    var intValue: Int? {
        switch self {
        case .int(let value): return value
        case .double(let value) where value.isFinite: return Int(exactly: value.rounded())
        case .string(let text): return Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
        default: return nil
        }
    }

    var int64Value: Int64? {
        switch self {
        case .int(let value): return Int64(value)
        case .double(let value) where value.isFinite && value >= 0: return Int64(exactly: value.rounded())
        case .string(let text): return Int64(text.trimmingCharacters(in: .whitespacesAndNewlines))
        default: return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let value): return value
        case .int(let value): return Double(value)
        case .string(let text): return Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
        default: return nil
        }
    }

    var stringValue: String? {
        guard case .string(let text) = self else { return nil }
        return text
    }

    var nonEmptyStringValue: String? {
        guard let text = stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        return text
    }
}

enum SharedJSON {
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try decoder.decode(type, from: data)
    }
}

public final class GLKVMClient: @unchecked Sendable {
    public enum ClientError: Error, Sendable {
        case invalidBaseURL
        case invalidURL
        case httpError(statusCode: Int, body: String?)
        case decodingFailed
    }

    public let baseURL: URL
    private let _authToken: Mutex<String?>

    public var authToken: String? {
        get { _authToken.withLock { $0 } }
        set { _authToken.withLock { $0 = newValue } }
    }

    let session: URLSession
    let trustDelegate: DeviceTLSDelegate?

    /// With `allowInsecureTLS`, the device's self-signed certificate is accepted if it matches
    /// the pin for `host:port` (see `DeviceTLSDelegate`); otherwise the system's checks apply.
    public init(
        host: String,
        port: Int = 443,
        authToken: String? = nil,
        allowInsecureTLS: Bool = true,
        configuration: URLSessionConfiguration = .default,
        defaults: UserDefaults = .standard
    ) throws {
        let scheme = Self.defaultHTTPScheme(for: port)
        guard let url = URL(string: "\(scheme)://\(host):\(port)") else {
            throw ClientError.invalidBaseURL
        }

        self.baseURL = url
        self._authToken = Mutex(authToken)

        let config = configuration.copy() as! URLSessionConfiguration
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 30
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false

        let trustDelegate = allowInsecureTLS ? DeviceTLSDelegate(host: host, port: port, defaults: defaults) : nil
        self.trustDelegate = trustDelegate
        self.session = URLSession(configuration: config, delegate: trustDelegate, delegateQueue: nil)
    }

    deinit {
        session.finishTasksAndInvalidate()
    }

    public func invalidate() {
        session.invalidateAndCancel()
    }

    /// Fingerprint of the certificate this client's connections presented, nil before the
    /// first TLS connection and for plain HTTP.
    public var serverCertificateFingerprint: String? {
        trustDelegate?.observedFingerprint
    }

    /// Runs a request; one the certificate pin stopped throws `DeviceCertificateMismatch`
    /// instead of a generic cancellation.
    func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch {
            if let mismatch = trustDelegate?.mismatch {
                throw mismatch
            }
            throw error
        }
    }

    public static func defaultHTTPScheme(for port: Int) -> String {
        switch port {
        case 80, 8080:
            return "http"
        default:
            return "https"
        }
    }

    public static func defaultWebSocketScheme(for port: Int) -> String {
        defaultHTTPScheme(for: port) == "https" ? "wss" : "ws"
    }

    public convenience init(
        device: KVMDevice,
        allowInsecureTLS: Bool = true,
        configuration: URLSessionConfiguration = .default,
        defaults: UserDefaults = .standard
    ) throws {
        try self.init(
            host: device.host,
            port: device.port,
            authToken: device.authToken.isEmpty ? nil : device.authToken,
            allowInsecureTLS: allowInsecureTLS,
            configuration: configuration,
            defaults: defaults
        )
    }

    func makeURL(path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw ClientError.invalidURL
        }

        components.path = "/" + trimmed
        if !queryItems.isEmpty {
            components.queryItems = queryItems
            // The console decodes query strings as forms. Preserve literal "+" in file names.
            if trimmed.hasPrefix("api/msd/") {
                components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            }
        }

        guard let url = components.url else {
            throw ClientError.invalidURL
        }

        return url
    }

    private static func httpError(statusCode: Int, data: Data, extractMessage: Bool) -> ClientError {
        let bodyString = String(data: data, encoding: .utf8)
        guard extractMessage,
              let wrapped = try? SharedJSON.decode(GLKVMResponse<GLKVMJSONObject>.self, from: data) else {
            return .httpError(statusCode: statusCode, body: bodyString)
        }
        if case .string(let s) = wrapped.result["error_msg"] {
            return .httpError(statusCode: statusCode, body: s)
        }
        if case .string(let s) = wrapped.result["message"] {
            return .httpError(statusCode: statusCode, body: s)
        }
        return .httpError(statusCode: statusCode, body: bodyString)
    }

    func performValidated(_ request: URLRequest, extractErrorMessage: Bool = true) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await perform(request)
        guard let http = response as? HTTPURLResponse else {
            throw ClientError.decodingFailed
        }
        guard (200...299).contains(http.statusCode) else {
            throw Self.httpError(statusCode: http.statusCode, data: data, extractMessage: extractErrorMessage)
        }
        return (data, http)
    }

    func send(
        _ method: String,
        _ path: String,
        query: [URLQueryItem],
        body: Data?,
        contentType: String?,
        cachePolicy: URLRequest.CachePolicy
    ) async throws -> (Data, HTTPURLResponse, URL) {
        let url = try makeURL(path: path, queryItems: query)

        var request = URLRequest(url: url, cachePolicy: cachePolicy)
        request.httpMethod = method
        request.httpBody = body

        if let contentType {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }

        if let authToken, !authToken.isEmpty {
            request.setValue("auth_token=\(authToken)", forHTTPHeaderField: "Cookie")
        }

        let (data, http) = try await performValidated(request)
        return (data, http, url)
    }

    func request<Response: Decodable>(
        method: String,
        path: String,
        query: [URLQueryItem] = [],
        body: Data? = nil,
        contentType: String? = nil,
        cachePolicy: URLRequest.CachePolicy = .useProtocolCachePolicy,
        responseType: Response.Type
    ) async throws -> Response {
        let (data, http, url) = try await send(
            method, path, query: query, body: body, contentType: contentType, cachePolicy: cachePolicy
        )

        do {
            return try SharedJSON.decode(Response.self, from: data)
        } catch {
            glkvmLogger.error("decode failed for \(url.path, privacy: .public) (status=\(http.statusCode), bytes=\(data.count)): \(String(describing: error), privacy: .public)")
            throw ClientError.decodingFailed
        }
    }

    func requestData(
        method: String,
        path: String,
        query: [URLQueryItem] = [],
        body: Data? = nil,
        contentType: String? = nil
    ) async throws -> Data {
        let (data, _, _) = try await send(
            method, path, query: query, body: body, contentType: contentType, cachePolicy: .useProtocolCachePolicy
        )
        return data
    }

    func postFormQuery(path: String, query: [URLQueryItem]) async throws {
        _ = try await request(
            method: "POST",
            path: path,
            query: query,
            body: Data(),
            contentType: "application/x-www-form-urlencoded",
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
    }

    public func websocketURL() throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw ClientError.invalidURL
        }
        components.scheme = baseURL.scheme == "http" ? "ws" : "wss"
        components.path = "/api/ws"
        guard let url = components.url else {
            throw ClientError.invalidURL
        }
        return url
    }
}

extension GLKVMClient.ClientError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .invalidBaseURL:
            return "invalidBaseURL"
        case .invalidURL:
            return "invalidURL"
        case .decodingFailed:
            return "decodingFailed"
        case .httpError(let statusCode, let body):
            if let body, !body.isEmpty {
                return "httpError(\(statusCode)): \(body)"
            }
            return "httpError(\(statusCode))"
        }
    }
}

extension GLKVMClient {
    /// `stream` tells kvmd whether this client watches the video. kvmd runs the video streamer
    /// only while at least one socket has it enabled.
    public func makeWebSocketClient(stream: Bool = true, decodeEvents: Bool = false) throws -> WebSocketClient {
        var url = try websocketURL()
        url.append(queryItems: [URLQueryItem(name: "stream", value: stream ? "1" : "0")])

        var request = URLRequest(url: url)
        if let authToken, !authToken.isEmpty {
            request.setValue("auth_token=\(authToken)", forHTTPHeaderField: "Cookie")
        }

        return WebSocketClient(session: session, request: request, decodeEvents: decodeEvents)
    }

    public actor WebSocketClient {
        public enum WebSocketError: Error, Sendable {
            case notConnected
            case encodingFailed
            case decodingFailed
        }

        private static let pingPayload = #"{"event_type":"ping","event":{}}"#
        private static let pingInterval: Duration = .seconds(5)
        private static let pingTolerance: Duration = .seconds(1)
        private static let pingIdleThreshold: Duration = .seconds(4)

        /// Finishes when the socket is closed, either by `disconnect()` or because the
        /// connection failed or the device closed it.
        public nonisolated let events: AsyncStream<GLKVMWebSocketEvent>
        private let continuation: AsyncStream<GLKVMWebSocketEvent>.Continuation

        private let session: URLSession
        private let request: URLRequest
        private let decodeEvents: Bool
        private let encoder = JSONEncoder()

        private var task: URLSessionWebSocketTask?
        private var receiveTask: Task<Void, Never>?
        private var pingTask: Task<Void, Never>?
        private var lastActivityTime: ContinuousClock.Instant?

        public init(session: URLSession, request: URLRequest, decodeEvents: Bool = false) {
            self.session = session
            self.request = request
            self.decodeEvents = decodeEvents

            let (events, continuation) = AsyncStream<GLKVMWebSocketEvent>.makeStream()
            self.events = events
            self.continuation = continuation
        }

        public func connect() {
            guard task == nil else { return }
            let ws = session.webSocketTask(with: request)
            task = ws
            lastActivityTime = .now
            ws.resume()

            receiveTask = Task { [weak self] in
                guard let self else { return }
                await self.receiveLoop(ws)
            }

            pingTask = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: Self.pingInterval, tolerance: Self.pingTolerance)
                    } catch {
                        break
                    }
                    guard let self, !Task.isCancelled else { break }
                    do {
                        try await self.sendPingIfIdle(ws)
                    } catch {
                        await self.handleClosed(ws)
                        break
                    }
                }
            }
        }

        private func sendPingIfIdle(_ ws: URLSessionWebSocketTask) async throws {
            guard task === ws else { return }
            if let lastActivityTime, lastActivityTime.duration(to: .now) < Self.pingIdleThreshold {
                return
            }
            try await ws.send(.string(Self.pingPayload))
            lastActivityTime = .now
        }

        /// Cleans up after the connection ended without `disconnect()`. Does nothing if `ws`
        /// is no longer the current task.
        private func handleClosed(_ ws: URLSessionWebSocketTask) {
            guard task === ws else { return }

            receiveTask?.cancel()
            receiveTask = nil

            pingTask?.cancel()
            pingTask = nil

            ws.cancel(with: .goingAway, reason: nil)
            task = nil
            lastActivityTime = nil

            continuation.finish()
        }

        public func disconnect() {
            receiveTask?.cancel()
            receiveTask = nil

            pingTask?.cancel()
            pingTask = nil

            task?.cancel(with: .goingAway, reason: nil)
            task = nil
            lastActivityTime = nil

            continuation.finish()
        }

        public func send(eventType: String, event: JSONValue = .object([:])) async throws {
            guard let task else {
                throw WebSocketError.notConnected
            }

            if eventType == "ping", event == .object([:]) {
                try await task.send(.string(Self.pingPayload))
                lastActivityTime = .now
                return
            }

            let payload = GLKVMWebSocketSend(eventType: eventType, event: event)
            let data: Data
            do {
                data = try encoder.encode(payload)
            } catch {
                throw WebSocketError.encodingFailed
            }

            let text = String(decoding: data, as: UTF8.self)
            try await task.send(.string(text))
            lastActivityTime = .now
        }

        private func sendBinary(_ data: Data) async throws {
            guard let task else {
                throw WebSocketError.notConnected
            }
            try await task.send(.data(data))
            lastActivityTime = .now
        }

        public func sendHidKey(key: String, state: Bool, finish: Bool = false) async throws {
            var payload = Data()
            payload.reserveCapacity(2 + key.utf8.count)
            payload.append(0x01)
            payload.append(state ? 0x01 : 0x00)
            payload.append(contentsOf: key.utf8)
            try await sendBinary(payload)

            if finish {
                let finishPayload = Data([0x01, 0x00])
                try await sendBinary(finishPayload)
            }
        }

        public func sendHidMouseButton(button: String, state: Bool) async throws {
            var payload = Data()
            payload.reserveCapacity(2 + button.utf8.count)
            payload.append(0x02)
            payload.append(state ? 0x01 : 0x00)
            payload.append(contentsOf: button.utf8)
            try await sendBinary(payload)
        }

        public func sendHidMouseMove(toX: Int, toY: Int) async throws {
            let sx = Int16(clamping: toX)
            let sy = Int16(clamping: toY)
            let ux = UInt16(bitPattern: sx)
            let uy = UInt16(bitPattern: sy)
            let payload = Data([
                0x03,
                UInt8((ux >> 8) & 0xFF),
                UInt8(ux & 0xFF),
                UInt8((uy >> 8) & 0xFF),
                UInt8(uy & 0xFF),
            ])
            try await sendBinary(payload)
        }

        private func sendHidDelta(opcode: UInt8, deltaX: Int, deltaY: Int, squash: Bool) async throws {
            let dx = UInt8(bitPattern: Int8(clamping: deltaX))
            let dy = UInt8(bitPattern: Int8(clamping: deltaY))
            try await sendBinary(Data([opcode, squash ? 0x01 : 0x00, dx, dy]))
        }

        public func sendHidMouseRelative(deltaX: Int, deltaY: Int, squash: Bool = false) async throws {
            try await sendHidDelta(opcode: 0x04, deltaX: deltaX, deltaY: deltaY, squash: squash)
        }

        public func sendHidMouseWheel(deltaX: Int, deltaY: Int, squash: Bool = false) async throws {
            try await sendHidDelta(opcode: 0x05, deltaX: deltaX, deltaY: deltaY, squash: squash)
        }

        private func receiveLoop(_ ws: URLSessionWebSocketTask) async {
            let decoder = decodeEvents ? JSONDecoder() : nil
            while !Task.isCancelled {
                do {
                    let msg = try await ws.receive()
                    lastActivityTime = .now
                    guard let decoder else { continue }
                    switch msg {
                    case .string(let text):
                        guard let data = text.data(using: .utf8) else { continue }
                        if let event = try? decoder.decode(GLKVMWebSocketEvent.self, from: data) {
                            continuation.yield(event)
                        }
                    case .data(let data):
                        if let event = try? decoder.decode(GLKVMWebSocketEvent.self, from: data) {
                            continuation.yield(event)
                        }
                    @unknown default:
                        break
                    }
                } catch {
                    break
                }
            }
            handleClosed(ws)
        }
    }
}
