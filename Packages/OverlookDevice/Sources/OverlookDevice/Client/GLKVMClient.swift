import Foundation
import Network
import OSLog
import OverlookFoundation
import Security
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
    public func makeWebSocketClient(
        stream: Bool = true,
        decodeEvents: Bool = false,
        events: Bool? = nil
    ) throws -> WebSocketClient {
        var url = try websocketURL()
        var queryItems = [URLQueryItem(name: "stream", value: stream ? "1" : "0")]
        if events == false || (events == nil && !decodeEvents) {
            queryItems.append(URLQueryItem(name: "events", value: "0"))
        }
        url.append(queryItems: queryItems)

        var request = URLRequest(url: url)
        if let authToken, !authToken.isEmpty {
            request.setValue("auth_token=\(authToken)", forHTTPHeaderField: "Cookie")
        }

        return WebSocketClient(
            session: session,
            request: request,
            decodeEvents: decodeEvents,
            trustDelegate: trustDelegate
        )
    }

    public actor WebSocketClient {
        public enum WebSocketError: Error, Sendable {
            case notConnected
            case encodingFailed
            case decodingFailed
        }

        private enum WireMessage: Sendable {
            case binary(Data)
            case text(String)
        }

        private protocol StreamTransport: AnyObject, Sendable {
            func start(
                onReady: @escaping @Sendable () -> Void,
                onMessage: @escaping @Sendable (WireMessage) -> Void,
                onClose: @escaping @Sendable () -> Void
            )
            func send(_ message: WireMessage, completion: @escaping @Sendable (Error?) -> Void)
            func closeAsync() async
        }

        private final class NWWebSocketTransport: StreamTransport, @unchecked Sendable {
            private let connection: NWConnection
            private let queue: DispatchQueue
            private let lock = NSLock()
            private var isReady = false
            private var isClosed = false

            static func makeParameters(
                url: URL,
                headers: [String: String]?,
                trustDelegate: DeviceTLSDelegate?,
                queue: DispatchQueue
            ) -> NWParameters {
                let tcpOptions = NWProtocolTCP.Options()
                tcpOptions.noDelay = true

                let isSecure = url.scheme?.lowercased() != "ws"
                let tlsOptions: NWProtocolTLS.Options?
                if isSecure {
                    let options = NWProtocolTLS.Options()
                    if let trustDelegate {
                        let host = url.host ?? ""
                        let port = url.port ?? 443
                        sec_protocol_options_set_verify_block(
                            options.securityProtocolOptions,
                            { _, secTrust, complete in
                                let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
                                let policy = SecPolicyCreateSSL(true, host as CFString)
                                if SecTrustSetPolicies(trust, policy) == errSecSuccess,
                                   SecTrustEvaluateWithError(trust, nil) {
                                    complete(true)
                                    return
                                }

                                guard let fingerprint = DeviceCertificatePins.leafFingerprint(of: trust),
                                      trustDelegate.accept(fingerprint, host: host, port: port) else {
                                    complete(false)
                                    return
                                }

                                complete(true)
                            },
                            queue
                        )
                    }
                    tlsOptions = options
                } else {
                    tlsOptions = nil
                }

                let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
                let wsOptions = NWProtocolWebSocket.Options()
                wsOptions.autoReplyPing = true
                if let headers, !headers.isEmpty {
                    let headerPairs = headers.map { (name: $0.key, value: $0.value) }
                    wsOptions.setAdditionalHeaders(headerPairs)
                }
                params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
                return params
            }

            init(url: URL, headers: [String: String]?, trustDelegate: DeviceTLSDelegate?) {
                let queue = DispatchQueue(label: "me.thebo.Overlook.ws-hid", qos: .userInteractive)
                self.queue = queue
                let params = Self.makeParameters(
                    url: url,
                    headers: headers,
                    trustDelegate: trustDelegate,
                    queue: queue
                )
                self.connection = NWConnection(to: .url(url), using: params)
            }

            func start(
                onReady: @escaping @Sendable () -> Void,
                onMessage: @escaping @Sendable (WireMessage) -> Void,
                onClose: @escaping @Sendable () -> Void
            ) {
                connection.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        let shouldNotify = self.lock.withLock { () -> Bool in
                            guard !self.isClosed, !self.isReady else { return false }
                            self.isReady = true
                            return true
                        }
                        if shouldNotify {
                            onReady()
                            self.receiveNext(onMessage: onMessage, onClose: onClose)
                        }
                    case .waiting, .failed, .cancelled:
                        let shouldNotify = self.lock.withLock { () -> Bool in
                            guard !self.isClosed else { return false }
                            self.isClosed = true
                            self.isReady = false
                            return true
                        }
                        if state != .cancelled {
                            self.connection.cancel()
                        }
                        if shouldNotify {
                            onClose()
                        }
                    case .setup, .preparing:
                        break
                    @unknown default:
                        break
                    }
                }
                connection.start(queue: queue)
            }

            private func receiveNext(
                onMessage: @escaping @Sendable (WireMessage) -> Void,
                onClose: @escaping @Sendable () -> Void
            ) {
                connection.receiveMessage { [weak self] data, context, isComplete, error in
                    guard let self else { return }
                    let closed = self.lock.withLock { self.isClosed }
                    guard !closed else { return }

                    if let error {
                        self.handleCloseFromPeerOrError(error: error, onClose: onClose)
                        return
                    }

                    let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
                    if isComplete && metadata == nil && (data?.isEmpty ?? true) {
                        self.handleCloseFromPeerOrError(error: nil, onClose: onClose)
                        return
                    }

                    if let metadata {
                        switch metadata.opcode {
                        case .close:
                            self.handleCloseFromPeerOrError(error: nil, onClose: onClose)
                            return
                        case .text:
                            if let data {
                                onMessage(.text(String(decoding: data, as: UTF8.self)))
                            }
                        case .binary:
                            if let data {
                                onMessage(.binary(data))
                            }
                        case .cont, .ping, .pong:
                            break
                        @unknown default:
                            break
                        }
                    } else if let data, !data.isEmpty {
                        onMessage(.binary(data))
                    }

                    self.receiveNext(onMessage: onMessage, onClose: onClose)
                }
            }

            private func handleCloseFromPeerOrError(error _: NWError?, onClose: @escaping @Sendable () -> Void) {
                let shouldNotify = lock.withLock { () -> Bool in
                    guard !isClosed else { return false }
                    isClosed = true
                    isReady = false
                    return true
                }
                connection.cancel()
                if shouldNotify {
                    onClose()
                }
            }

            func send(_ message: WireMessage, completion: @escaping @Sendable (Error?) -> Void) {
                let closed = lock.withLock { isClosed }
                guard !closed else {
                    completion(WebSocketError.notConnected)
                    return
                }

                let opcode: NWProtocolWebSocket.Opcode
                let payload: Data
                switch message {
                case .binary(let data):
                    opcode = .binary
                    payload = data
                case .text(let text):
                    opcode = .text
                    payload = Data(text.utf8)
                }

                let metadata = NWProtocolWebSocket.Metadata(opcode: opcode)
                let context = NWConnection.ContentContext(identifier: "ws", metadata: [metadata])
                connection.send(content: payload, contentContext: context, isComplete: true, completion: .contentProcessed { error in
                    completion(error)
                })
            }

            func closeAsync() async {
                enum CloseAction {
                    case alreadyClosed
                    case cancelImmediately
                    case sendCloseFrameThenCancel
                }

                let action = lock.withLock { () -> CloseAction in
                    if isClosed { return .alreadyClosed }
                    let wasReady = isReady
                    isClosed = true
                    isReady = false
                    return wasReady ? .sendCloseFrameThenCancel : .cancelImmediately
                }

                switch action {
                case .alreadyClosed:
                    return
                case .cancelImmediately:
                    connection.cancel()
                    return
                case .sendCloseFrameThenCancel:
                    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                        let settled = Mutex(false)
                        @Sendable func finish() {
                            let shouldResume = settled.withLock { done -> Bool in
                                guard !done else { return false }
                                done = true
                                return true
                            }
                            if shouldResume {
                                continuation.resume()
                            }
                        }

                        queue.asyncAfter(deadline: .now() + .milliseconds(50)) { [weak self] in
                            self?.connection.cancel()
                            finish()
                        }

                        let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
                        metadata.closeCode = .protocolCode(.goingAway)
                        let context = NWConnection.ContentContext(identifier: "ws-close", metadata: [metadata])
                        connection.send(
                            content: nil,
                            contentContext: context,
                            isComplete: true,
                            completion: .contentProcessed { [weak self] _ in
                                self?.connection.cancel()
                                finish()
                            }
                        )
                    }
                }
            }
        }

        private final class URLSessionWebSocketTransport: StreamTransport, @unchecked Sendable {
            private let task: URLSessionWebSocketTask
            private let lock = NSLock()
            private var isClosed = false
            private var receiveTask: Task<Void, Never>?

            init(session: URLSession, request: URLRequest) {
                self.task = session.webSocketTask(with: request)
            }

            func start(
                onReady: @escaping @Sendable () -> Void,
                onMessage: @escaping @Sendable (WireMessage) -> Void,
                onClose: @escaping @Sendable () -> Void
            ) {
                task.resume()
                onReady()

                let receiveTask = Task { [weak self] in
                    guard let self else { return }
                    while !Task.isCancelled {
                        do {
                            let msg = try await self.task.receive()
                            switch msg {
                            case .string(let text):
                                onMessage(.text(text))
                            case .data(let data):
                                onMessage(.binary(data))
                            @unknown default:
                                break
                            }
                        } catch {
                            break
                        }
                    }
                    let shouldNotify = self.lock.withLock { () -> Bool in
                        guard !self.isClosed else { return false }
                        self.isClosed = true
                        return true
                    }
                    if shouldNotify {
                        self.task.cancel(with: .goingAway, reason: nil)
                        onClose()
                    }
                }
                lock.withLock {
                    if isClosed {
                        receiveTask.cancel()
                    } else {
                        self.receiveTask = receiveTask
                    }
                }
            }

            func send(_ message: WireMessage, completion: @escaping @Sendable (Error?) -> Void) {
                let closed = lock.withLock { isClosed }
                guard !closed else {
                    completion(WebSocketError.notConnected)
                    return
                }

                let wsMessage: URLSessionWebSocketTask.Message = switch message {
                case .binary(let data): .data(data)
                case .text(let text): .string(text)
                }
                task.send(wsMessage) { error in
                    completion(error)
                }
            }

            func closeAsync() async {
                let receiveTask = lock.withLock { () -> Task<Void, Never>? in
                    guard !isClosed else { return nil }
                    isClosed = true
                    let rt = self.receiveTask
                    self.receiveTask = nil
                    return rt
                }
                receiveTask?.cancel()
                task.cancel(with: .goingAway, reason: nil)
            }
        }

        private final class SendQueue: Sendable {
            private struct PendingItem: Sendable {
                let message: WireMessage
                let enqueuedNs: UInt64
                let continuation: CheckedContinuation<Void, Error>?
            }

            private struct State: Sendable {
                var transport: (any StreamTransport)?
                var isReady = false
                var isSending = false
                var queue: [PendingItem] = []
                var headIndex = 0
                var lastActivityNs: UInt64 = 0
            }

            private let state = Mutex(State())
            let metrics: HIDTransportMetrics

            init(metrics: HIDTransportMetrics) {
                self.metrics = metrics
            }

            var hasTransport: Bool {
                state.withLock { $0.transport != nil }
            }

            var lastActivityNs: UInt64 {
                state.withLock { $0.lastActivityNs }
            }

            func touchActivity() {
                let now = DispatchTime.now().uptimeNanoseconds
                state.withLock { state in
                    if state.transport != nil {
                        state.lastActivityNs = now
                    }
                }
            }

            func attach(_ transport: any StreamTransport, initiallyReady: Bool) -> Bool {
                let now = DispatchTime.now().uptimeNanoseconds
                return state.withLock { state in
                    guard state.transport == nil else { return false }
                    state.transport = transport
                    state.isReady = initiallyReady
                    state.isSending = false
                    state.queue.removeAll(keepingCapacity: true)
                    state.headIndex = 0
                    state.lastActivityNs = now
                    return true
                }
            }

            func markReady(for transport: any StreamTransport) {
                let popped = state.withLock { state -> PendingItem? in
                    guard state.transport === transport else { return nil }
                    state.isReady = true
                    state.lastActivityNs = DispatchTime.now().uptimeNanoseconds
                    guard !state.isSending else { return nil }
                    guard let next = Self.popNext(from: &state) else { return nil }
                    state.isSending = true
                    return next
                }
                if let popped {
                    dispatch(popped, on: transport)
                }
            }

            func enqueue(_ message: WireMessage, continuation: CheckedContinuation<Void, Error>? = nil) -> Bool {
                let now = DispatchTime.now().uptimeNanoseconds
                enum Action {
                    case disconnected
                    case queued
                    case sendNow(any StreamTransport, PendingItem)
                }

                let action = state.withLock { state -> Action in
                    guard let transport = state.transport else { return .disconnected }
                    let item = PendingItem(message: message, enqueuedNs: now, continuation: continuation)
                    if state.isReady && !state.isSending && state.headIndex >= state.queue.count {
                        state.isSending = true
                        return .sendNow(transport, item)
                    }
                    state.queue.append(item)
                    if state.isReady && !state.isSending, let next = Self.popNext(from: &state) {
                        state.isSending = true
                        return .sendNow(transport, next)
                    }
                    return .queued
                }

                switch action {
                case .disconnected:
                    continuation?.resume(throwing: WebSocketError.notConnected)
                    return false
                case .queued:
                    return true
                case .sendNow(let transport, let item):
                    dispatch(item, on: transport)
                    return true
                }
            }

            func detachAndDrain(expectedTransport: (any StreamTransport)? = nil) -> (any StreamTransport)? {
                let (transport, dropped) = state.withLock { state -> ((any StreamTransport)?, [PendingItem]) in
                    if let expectedTransport, state.transport !== expectedTransport {
                        return (nil, [])
                    }
                    guard let transport = state.transport else { return (nil, []) }
                    state.transport = nil
                    state.isReady = false
                    state.isSending = false
                    let dropped = Array(state.queue[state.headIndex...])
                    state.queue.removeAll(keepingCapacity: true)
                    state.headIndex = 0
                    return (transport, dropped)
                }
                for item in dropped {
                    item.continuation?.resume(throwing: WebSocketError.notConnected)
                }
                return transport
            }

            private func dispatch(_ item: PendingItem, on transport: any StreamTransport) {
                transport.send(item.message) { [weak self] error in
                    guard let self else {
                        item.continuation?.resume(throwing: error ?? WebSocketError.notConnected)
                        return
                    }
                    let now = DispatchTime.now().uptimeNanoseconds
                    if error == nil, case .binary = item.message {
                        self.metrics.record(nanoseconds: now &- item.enqueuedNs)
                    }
                    if let error {
                        item.continuation?.resume(throwing: error)
                    } else {
                        item.continuation?.resume()
                    }

                    enum NextStep {
                        case idle
                        case send(PendingItem)
                        case drop([PendingItem])
                    }

                    let nextStep = self.state.withLock { state -> NextStep in
                        guard state.transport === transport else {
                            state.isSending = false
                            let dropped = Array(state.queue[state.headIndex...])
                            state.queue.removeAll(keepingCapacity: true)
                            state.headIndex = 0
                            return dropped.isEmpty ? .idle : .drop(dropped)
                        }
                        if error == nil {
                            state.lastActivityNs = now
                        }
                        guard state.isReady, let next = Self.popNext(from: &state) else {
                            state.isSending = false
                            return .idle
                        }
                        return .send(next)
                    }

                    switch nextStep {
                    case .idle:
                        break
                    case .send(let nextItem):
                        self.dispatch(nextItem, on: transport)
                    case .drop(let dropped):
                        for pending in dropped {
                            pending.continuation?.resume(throwing: WebSocketError.notConnected)
                        }
                    }
                }
            }

            private static func popNext(from state: inout State) -> PendingItem? {
                guard state.headIndex < state.queue.count else { return nil }
                let item = state.queue[state.headIndex]
                state.headIndex += 1
                if state.headIndex == state.queue.count {
                    state.queue.removeAll(keepingCapacity: true)
                    state.headIndex = 0
                } else if state.headIndex >= 64 && state.headIndex * 2 >= state.queue.count {
                    state.queue.removeFirst(state.headIndex)
                    state.headIndex = 0
                }
                return item
            }
        }

        private static let pingPayload = #"{"event_type":"ping","event":{}}"#
        private static let pingInterval: Duration = .seconds(5)
        private static let pingTolerance: Duration = .seconds(1)
        private static let pingIdleThresholdNs: UInt64 = 4_000_000_000
        private static let defaultProtocolClassIDs: Set<ObjectIdentifier> = {
            Set((URLSessionConfiguration.default.protocolClasses ?? []).map { ObjectIdentifier($0) })
        }()

        static func usesCustomURLProtocol(_ configuration: URLSessionConfiguration) -> Bool {
            guard let configured = configuration.protocolClasses else { return false }
            return configured.contains { !defaultProtocolClassIDs.contains(ObjectIdentifier($0)) }
        }

        /// Finishes when the socket is closed, either by `disconnect()` or because the
        /// connection failed or the device closed it.
        public nonisolated let events: AsyncStream<GLKVMWebSocketEvent>
        public nonisolated let metrics: HIDTransportMetrics
        private nonisolated let continuation: AsyncStream<GLKVMWebSocketEvent>.Continuation
        private nonisolated let sendQueue: SendQueue

        private let session: URLSession
        private let request: URLRequest
        private let decodeEvents: Bool
        private let trustDelegate: DeviceTLSDelegate?
        private let encoder = JSONEncoder()

        private var activeTransport: (any StreamTransport)?
        private var pingTask: Task<Void, Never>?
        private var pingInterval: Duration = WebSocketClient.pingInterval
        private var pingTolerance: Duration = WebSocketClient.pingTolerance
        private var pingIdleThresholdNs: UInt64 = WebSocketClient.pingIdleThresholdNs

        public init(
            session: URLSession,
            request: URLRequest,
            decodeEvents: Bool = false,
            trustDelegate: DeviceTLSDelegate? = nil,
            metrics: HIDTransportMetrics = HIDTransportMetrics()
        ) {
            self.session = session
            self.request = request
            self.decodeEvents = decodeEvents
            self.trustDelegate = trustDelegate
            self.metrics = metrics
            self.sendQueue = SendQueue(metrics: metrics)

            let (events, continuation) = AsyncStream<GLKVMWebSocketEvent>.makeStream()
            self.events = events
            self.continuation = continuation
        }

        var isUsingNWConnectionTransport: Bool {
            activeTransport is NWWebSocketTransport
        }

        var connectionURL: URL? {
            request.url
        }

        static func makeNWParametersForTesting(
            url: URL,
            headers: [String: String]? = nil,
            trustDelegate: DeviceTLSDelegate? = nil
        ) -> NWParameters {
            NWWebSocketTransport.makeParameters(
                url: url,
                headers: headers,
                trustDelegate: trustDelegate,
                queue: DispatchQueue(label: "test")
            )
        }

        func setPingTimingsForTesting(interval: Duration, tolerance: Duration, idleThresholdNs: UInt64) {
            pingInterval = interval
            pingTolerance = tolerance
            pingIdleThresholdNs = idleThresholdNs
        }

        public func connect() {
            guard activeTransport == nil, let url = request.url else { return }

            let useFallback = Self.usesCustomURLProtocol(session.configuration)
            let transport: any StreamTransport
            let initiallyReady: Bool
            if useFallback {
                transport = URLSessionWebSocketTransport(session: session, request: request)
                initiallyReady = true
            } else {
                transport = NWWebSocketTransport(
                    url: url,
                    headers: request.allHTTPHeaderFields,
                    trustDelegate: trustDelegate
                )
                initiallyReady = false
            }

            guard sendQueue.attach(transport, initiallyReady: initiallyReady) else { return }
            activeTransport = transport

            let sendQueue = self.sendQueue
            let decodeEvents = self.decodeEvents
            let continuation = self.continuation
            let decoder = decodeEvents ? JSONDecoder() : nil

            transport.start(
                onReady: {
                    sendQueue.markReady(for: transport)
                },
                onMessage: { message in
                    sendQueue.touchActivity()
                    guard let decoder else { return }
                    let data: Data
                    switch message {
                    case .text(let text):
                        data = Data(text.utf8)
                    case .binary(let binary):
                        data = binary
                    }
                    if let event = try? decoder.decode(GLKVMWebSocketEvent.self, from: data) {
                        continuation.yield(event)
                    }
                },
                onClose: { [weak self] in
                    _ = sendQueue.detachAndDrain(expectedTransport: transport)
                    continuation.finish()
                    Task { await self?.handleClosed(transport) }
                }
            )

            let interval = pingInterval
            let tolerance = pingTolerance
            pingTask = Task { [weak self] in
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: interval, tolerance: tolerance)
                    } catch {
                        break
                    }
                    guard let self, !Task.isCancelled else { break }
                    do {
                        try await self.sendPingIfIdle(for: transport)
                    } catch {
                        await self.handleClosed(transport)
                        break
                    }
                }
            }
        }

        private func sendPingIfIdle(for transport: any StreamTransport) async throws {
            guard activeTransport === transport else { return }
            let elapsedNs = DispatchTime.now().uptimeNanoseconds &- sendQueue.lastActivityNs
            if elapsedNs < pingIdleThresholdNs {
                return
            }
            try await sendQueued(.text(Self.pingPayload))
        }

        /// Cleans up after the connection ended without `disconnect()`. Does nothing if `transport`
        /// is no longer the current transport.
        private func handleClosed(_ transport: any StreamTransport) async {
            guard activeTransport === transport else { return }

            pingTask?.cancel()
            pingTask = nil
            activeTransport = nil

            let detached = sendQueue.detachAndDrain(expectedTransport: transport)
            await detached?.closeAsync()
            continuation.finish()
        }

        public func disconnect() async {
            pingTask?.cancel()
            pingTask = nil

            let transport = activeTransport
            activeTransport = nil

            let detached = sendQueue.detachAndDrain() ?? transport
            await detached?.closeAsync()
            continuation.finish()
        }

        private nonisolated func sendQueued(_ message: WireMessage) async throws {
            try await withCheckedThrowingContinuation { continuation in
                _ = sendQueue.enqueue(message, continuation: continuation)
            }
        }

        public func send(eventType: String, event: JSONValue = .object([:])) async throws {
            guard sendQueue.hasTransport else {
                throw WebSocketError.notConnected
            }

            if eventType == "ping", event == .object([:]) {
                try await sendQueued(.text(Self.pingPayload))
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
            try await sendQueued(.text(text))
        }

        // MARK: - Synchronous Non-Blocking HID Enqueue

        @discardableResult
        public nonisolated func enqueueHidKey(key: String, state: Bool, finish: Bool = false) -> Bool {
            sendQueue.enqueue(.binary(Self.encodeHidKey(key: key, state: state, finish: finish)))
        }

        @discardableResult
        public nonisolated func enqueueHidMouseButton(button: String, state: Bool) -> Bool {
            sendQueue.enqueue(.binary(Self.encodeHidMouseButton(button: button, state: state)))
        }

        @discardableResult
        public nonisolated func enqueueHidMouseMove(toX: Int, toY: Int) -> Bool {
            sendQueue.enqueue(.binary(Self.encodeHidMouseMove(toX: toX, toY: toY)))
        }

        @discardableResult
        public nonisolated func enqueueHidMouseRelative(deltaX: Int, deltaY: Int, squash: Bool = false) -> Bool {
            sendQueue.enqueue(.binary(Self.encodeHidDelta(opcode: 0x04, deltaX: deltaX, deltaY: deltaY, squash: squash)))
        }

        @discardableResult
        public nonisolated func enqueueHidMouseWheel(deltaX: Int, deltaY: Int, squash: Bool = false) -> Bool {
            sendQueue.enqueue(.binary(Self.encodeHidDelta(opcode: 0x05, deltaX: deltaX, deltaY: deltaY, squash: squash)))
        }

        // MARK: - Async Wire-Barrier HID Sends

        public nonisolated func sendHidKey(key: String, state: Bool, finish: Bool = false) async throws {
            try await sendQueued(.binary(Self.encodeHidKey(key: key, state: state, finish: finish)))
        }

        public nonisolated func sendHidMouseButton(button: String, state: Bool) async throws {
            try await sendQueued(.binary(Self.encodeHidMouseButton(button: button, state: state)))
        }

        public nonisolated func sendHidMouseMove(toX: Int, toY: Int) async throws {
            try await sendQueued(.binary(Self.encodeHidMouseMove(toX: toX, toY: toY)))
        }

        public nonisolated func sendHidMouseRelative(deltaX: Int, deltaY: Int, squash: Bool = false) async throws {
            try await sendQueued(.binary(Self.encodeHidDelta(opcode: 0x04, deltaX: deltaX, deltaY: deltaY, squash: squash)))
        }

        public nonisolated func sendHidMouseWheel(deltaX: Int, deltaY: Int, squash: Bool = false) async throws {
            try await sendQueued(.binary(Self.encodeHidDelta(opcode: 0x05, deltaX: deltaX, deltaY: deltaY, squash: squash)))
        }

        // MARK: - Binary Frame Encoders

        private nonisolated static func encodeHidKey(key: String, state: Bool, finish: Bool) -> Data {
            var payload = Data()
            payload.reserveCapacity(2 + key.utf8.count)
            payload.append(0x01)
            let flags: UInt8 = (state ? 0x01 : 0x00) | (finish ? 0x02 : 0x00)
            payload.append(flags)
            payload.append(contentsOf: key.utf8)
            return payload
        }

        private nonisolated static func encodeHidMouseButton(button: String, state: Bool) -> Data {
            var payload = Data()
            payload.reserveCapacity(2 + button.utf8.count)
            payload.append(0x02)
            payload.append(state ? 0x01 : 0x00)
            payload.append(contentsOf: button.utf8)
            return payload
        }

        private nonisolated static func encodeHidMouseMove(toX: Int, toY: Int) -> Data {
            let sx = Int16(clamping: toX)
            let sy = Int16(clamping: toY)
            let ux = UInt16(bitPattern: sx)
            let uy = UInt16(bitPattern: sy)
            return Data([
                0x03,
                UInt8((ux >> 8) & 0xFF),
                UInt8(ux & 0xFF),
                UInt8((uy >> 8) & 0xFF),
                UInt8(uy & 0xFF),
            ])
        }

        private nonisolated static func encodeHidDelta(opcode: UInt8, deltaX: Int, deltaY: Int, squash: Bool) -> Data {
            let dx = UInt8(bitPattern: Int8(clamping: deltaX))
            let dy = UInt8(bitPattern: Int8(clamping: deltaY))
            return Data([opcode, squash ? 0x01 : 0x00, dx, dy])
        }
    }
}
