import Foundation
import Network
import SwiftUI
import Testing
#if os(macOS)
import AppKit
#endif
@testable import OverlookUI
@testable import OverlookDevice
@testable import OverlookFoundation
@testable import OverlookInput
@testable import OverlookStreaming

private actor InMemoryCredentials: DeviceCredentialStoring {
    private var items: [String: String] = [:]

    func read(_ kind: Kind, account: String) -> String? {
        items["\(kind.rawValue):\(account)"]
    }

    func save(_ value: String, as kind: Kind, account: String) -> Bool {
        items["\(kind.rawValue):\(account)"] = value
        return true
    }

    func delete(_ kind: Kind, account: String) {
        items["\(kind.rawValue):\(account)"] = nil
    }

    func accounts(of kind: Kind) -> Set<String> { [] }
}

private final class StubATXProtocol: URLProtocol, @unchecked Sendable {
    enum ATXReply: Sendable {
        case http(Int, String)
        case error(URLError.Code)
        case delayed(TimeInterval, Int, String)
    }

    nonisolated(unsafe) static var atxReplyByHost: [String: ATXReply] = [:]
    nonisolated(unsafe) static var atxRequestCountByHost: [String: Int] = [:]
    nonisolated(unsafe) static var authCheckStatus = 200
    nonisolated(unsafe) static var streamerStateJSON = #"{"ok":true,"result":{"streamer":{"source":{"online":true},"hdmi":{"signal":true}}}}"#
    private static let lock = NSLock()
    private var cancelled = false

    static func reset() {
        lock.withLock {
            atxReplyByHost = [:]
            atxRequestCountByHost = [:]
            authCheckStatus = 200
        }
    }

    static func setATXReply(_ reply: ATXReply, forHost host: String) {
        lock.withLock {
            atxReplyByHost[host] = reply
        }
    }

    static func atxRequestCount(forHost host: String) -> Int {
        lock.withLock {
            atxRequestCountByHost[host] ?? 0
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func stopLoading() {
        cancelled = true
    }

    override func startLoading() {
        guard let url = request.url else { return }
        let host = url.host ?? ""
        switch url.path {
        case "/api/atx":
            let reply: ATXReply = Self.lock.withLock {
                Self.atxRequestCountByHost[host, default: 0] += 1
                return Self.atxReplyByHost[host] ?? .http(404, #"{"ok":false,"result":{}}"#)
            }
            switch reply {
            case .http(let status, let body):
                send(status: status, json: body, url: url)
            case .error(let code):
                client?.urlProtocol(self, didFailWithError: URLError(code))
            case .delayed(let seconds, let status, let body):
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) { [weak self] in
                    guard let self, !self.cancelled else { return }
                    self.send(status: status, json: body, url: url)
                }
            }
        case "/api/auth/check":
            let status = Self.lock.withLock { Self.authCheckStatus }
            send(status: status, json: #"{"ok":\#(status == 200),"result":{}}"#, url: url)
        case "/api/hid/set_connected":
            send(status: 200, json: #"{"ok":true,"result":{}}"#, url: url)
        case "/api/turn/get_turn":
            send(status: 404, json: #"{"ok":false,"result":{}}"#, url: url)
        case "/api/system/get_config":
            send(status: 200, json: #"{"ok":true,"result":{"success":true,"config":{}}}"#, url: url)
        case "/api/hid/keymaps":
            send(status: 200, json: #"{"ok":true,"result":{"keymaps":{"default":"en-us","available":["en-us"]}}}"#, url: url)
        case "/api/streamer":
            let json = Self.lock.withLock { Self.streamerStateJSON }
            send(status: 200, json: json, url: url)
        case "/api/upgrade/get_edid":
            send(status: 200, json: #"{"ok":true,"result":""}"#, url: url)
        case "/api/msd":
            send(status: 200, json: #"{"ok":true,"result":{"enabled":true,"online":true,"busy":false,"drive":{"connected":false}}}"#, url: url)
        default:
            send(status: 404, json: #"{"ok":false,"result":{}}"#, url: url)
        }
    }

    private func send(status: Int, json: String, url: URL) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized)
@MainActor
struct ATXAvailabilityTests {
    private func makeTestEnvironment() -> (
        suite: String,
        defaults: UserDefaults,
        config: URLSessionConfiguration,
        manager: KVMDeviceManager,
        context: ViewerSessionCoordinator.Context
    ) {
        let suite = "Overlook.ATXAvailability.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubATXProtocol.self]
        let manager = KVMDeviceManager(
            deviceDefaults: defaults,
            credentials: InMemoryCredentials(),
            clientConfiguration: config
        )
        let context = ViewerSessionCoordinator.Context(
            webRTCManager: WebRTCManager(),
            inputManager: InputManager(),
            kvmDeviceManager: manager,
            sessionRecovery: SessionRecovery(),
            powerProfile: PowerProfile()
        )
        return (suite, defaults, config, manager, context)
    }

    private func waitUntil(
        timeout: Duration = .seconds(3),
        _ condition: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }

    private func makeLocalTCPListener() async throws -> (NWListener, Int) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { $0.cancel() }
        let port = await withCheckedContinuation { continuation in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    continuation.resume(returning: Int(listener.port!.rawValue))
                case .failed(let error):
                    fatalError("Failed to bind local test port: \(error)")
                default:
                    break
                }
            }
            listener.start(queue: .main)
        }
        return (listener, port)
    }

    @Test func refreshTransitionsAcrossEnabledDisabled404AndError() async throws {
        StubATXProtocol.reset()
        let env = makeTestEnvironment()
        defer { env.defaults.removePersistentDomain(forName: env.suite) }

        let coordinator = ViewerSessionCoordinator()
        #expect(!coordinator.isATXAvailable)

        let host = "atx-transitions.invalid"
        let client = try GLKVMClient(host: host, allowInsecureTLS: false, configuration: env.config)
        env.manager.glkvmClient = client

        // Disconnected state always stays unavailable even if client responds enabled.
        StubATXProtocol.setATXReply(.http(200, #"{"ok":true,"result":{"enabled":true,"busy":false,"power":"on"}}"#), forHost: host)
        coordinator.refreshATXAvailability(context: env.context)
        #expect(!coordinator.isATXAvailable)

        // Connected + enabled: true -> available.
        coordinator.isConnected = true
        coordinator.refreshATXAvailability(context: env.context)
        try await waitUntil { coordinator.isATXAvailable }

        // Connected + enabled: false -> unavailable.
        StubATXProtocol.setATXReply(.http(200, #"{"ok":true,"result":{"enabled":false,"busy":false}}"#), forHost: host)
        coordinator.refreshATXAvailability(context: env.context)
        try await waitUntil { !coordinator.isATXAvailable }

        // Back to enabled: true, then HTTP 404 -> unavailable.
        StubATXProtocol.setATXReply(.http(200, #"{"ok":true,"result":{"enabled":true,"busy":false,"leds":{"power":false}}}"#), forHost: host)
        coordinator.refreshATXAvailability(context: env.context)
        try await waitUntil { coordinator.isATXAvailable }

        StubATXProtocol.setATXReply(.http(404, #"{"ok":false,"result":{}}"#), forHost: host)
        coordinator.refreshATXAvailability(context: env.context)
        try await waitUntil { !coordinator.isATXAvailable }

        // Back to enabled: true, then network error -> unavailable.
        StubATXProtocol.setATXReply(.http(200, #"{"ok":true,"result":{"enabled":true,"busy":false}}"#), forHost: host)
        coordinator.refreshATXAvailability(context: env.context)
        try await waitUntil { coordinator.isATXAvailable }

        StubATXProtocol.setATXReply(.error(.timedOut), forHost: host)
        coordinator.refreshATXAvailability(context: env.context)
        try await waitUntil { !coordinator.isATXAvailable }
    }

    @Test func staleProbeReplyFromPriorClientDoesNotLeak() async throws {
        StubATXProtocol.reset()
        let env = makeTestEnvironment()
        defer { env.defaults.removePersistentDomain(forName: env.suite) }

        let oldHost = "old-kvm.invalid"
        let newHost = "new-kvm.invalid"
        let oldClient = try GLKVMClient(host: oldHost, allowInsecureTLS: false, configuration: env.config)
        let newClient = try GLKVMClient(host: newHost, allowInsecureTLS: false, configuration: env.config)

        StubATXProtocol.setATXReply(
            .delayed(0.2, 200, #"{"ok":true,"result":{"enabled":true,"busy":false,"power":"on"}}"#),
            forHost: oldHost
        )
        StubATXProtocol.setATXReply(
            .http(200, #"{"ok":true,"result":{"enabled":false,"busy":false}}"#),
            forHost: newHost
        )

        let coordinator = ViewerSessionCoordinator()
        coordinator.isConnected = true
        env.manager.glkvmClient = oldClient
        coordinator.refreshATXAvailability(context: env.context)
        try await waitUntil { StubATXProtocol.atxRequestCount(forHost: oldHost) == 1 }

        // Switch active client to newClient (which has no ATX board) before oldClient replies.
        env.manager.glkvmClient = newClient
        coordinator.refreshATXAvailability(context: env.context)
        try await waitUntil { StubATXProtocol.atxRequestCount(forHost: newHost) == 1 }

        // Wait longer than oldClient's delayed reply.
        try await Task.sleep(for: .milliseconds(300))
        #expect(!coordinator.isATXAvailable)

        // Direct updateATXAvailability from oldClient must also be ignored while newClient is active.
        coordinator.updateATXAvailability(from: ATXState(enabled: true, busy: false, poweredOn: true), for: oldClient)
        #expect(!coordinator.isATXAvailable)

        // Direct updateATXAvailability from nil or while disconnected resets to false.
        coordinator.updateATXAvailability(from: ATXState(enabled: true, busy: false, poweredOn: true), for: newClient)
        #expect(coordinator.isATXAvailable)
        coordinator.updateATXAvailability(from: nil, for: newClient)
        #expect(!coordinator.isATXAvailable)

        // Disconnecting resets availability even if an enabled state arrives afterward.
        coordinator.updateATXAvailability(from: ATXState(enabled: true, busy: false, poweredOn: true), for: newClient)
        #expect(coordinator.isATXAvailable)
        coordinator.endSession(showConnectionsOverlay: false, context: env.context)
        #expect(!coordinator.isConnected)
        #expect(!coordinator.isATXAvailable)
        coordinator.updateATXAvailability(from: ATXState(enabled: true, busy: false, poweredOn: true), for: newClient)
        #expect(!coordinator.isATXAvailable)
    }

    @Test func connectReconnectRecoverAndDisconnectLifecycleUpdatesATXAvailability() async throws {
        StubATXProtocol.reset()
        let env = makeTestEnvironment()
        defer { env.defaults.removePersistentDomain(forName: env.suite) }

        let (listener, port) = try await makeLocalTCPListener()
        defer { listener.cancel() }

        let device = env.manager.addManualDevice(host: "127.0.0.1", port: port, type: .glinetComet, authToken: "token")
        StubATXProtocol.setATXReply(.http(200, #"{"ok":true,"result":{"enabled":true,"busy":false,"power":"on"}}"#), forHost: "127.0.0.1")

        let coordinator = ViewerSessionCoordinator()
        coordinator.isATXAvailable = true
        coordinator.connectToDevice(device, context: env.context)
        // Starting connectToDevice immediately resets isATXAvailable before the async probe completes.
        #expect(!coordinator.isATXAvailable)

        try await waitUntil { coordinator.isConnected && coordinator.isATXAvailable }
        try await waitUntil { !env.manager.isStartingConnection }

        // Reconnect re-probes and picks up board removal.
        let countBeforeReconnect = StubATXProtocol.atxRequestCount(forHost: "127.0.0.1")
        StubATXProtocol.setATXReply(.http(200, #"{"ok":true,"result":{"enabled":false,"busy":false}}"#), forHost: "127.0.0.1")
        coordinator.reconnectToConnectedDevice(resuming: true, context: env.context)
        try await waitUntil(timeout: .seconds(5)) {
            !coordinator.isATXAvailable &&
            !coordinator.isReconnecting &&
            StubATXProtocol.atxRequestCount(forHost: "127.0.0.1") > countBeforeReconnect
        }

        // Session recovery re-probes and picks up board re-attachment.
        StubATXProtocol.setATXReply(.http(200, #"{"ok":true,"result":{"enabled":true,"busy":false,"power":"off"}}"#), forHost: "127.0.0.1")
        let client = try #require(env.manager.glkvmClient)
        let result = await coordinator.recoverSession(device: env.manager.connectedDevice, client: client, context: env.context)
        if case .negotiating = result {
        } else {
            Issue.record("Expected .negotiating recovery result")
        }
        try await waitUntil { coordinator.isATXAvailable }

        #if os(macOS)
        StubATXProtocol.setATXReply(.http(404, #"{"ok":false,"result":{}}"#), forHost: "127.0.0.1")
        await coordinator.resumeStreamFromBackground(context: env.context)
        try await waitUntil { !coordinator.isATXAvailable }

        StubATXProtocol.setATXReply(.http(200, #"{"ok":true,"result":{"enabled":true,"busy":false,"power":"on"}}"#), forHost: "127.0.0.1")
        await coordinator.resumeStreamFromBackground(context: env.context)
        try await waitUntil { coordinator.isATXAvailable }
        #endif

        coordinator.endSession(showConnectionsOverlay: false, context: env.context)
        #expect(!coordinator.isConnected)
        #expect(!coordinator.isATXAvailable)
    }

    @Test func settingsPageSearchScopesHardwareATXKeywords() {
        #expect(!SettingsPage.matching("atx", isATXAvailable: false).contains(.hardware))
        #expect(!SettingsPage.matching("power", isATXAvailable: false).contains(.hardware))
        #expect(SettingsPage.matching("virtual storage", isATXAvailable: false).contains(.hardware))
        #expect(SettingsPage.matching("msd", isATXAvailable: false).contains(.hardware))

        #expect(SettingsPage.matching("atx", isATXAvailable: true).contains(.hardware))
        #expect(SettingsPage.matching("power", isATXAvailable: true).contains(.hardware))
        #expect(SettingsPage.matching("atx power", isATXAvailable: true).contains(.hardware))
        // Display/Video still matches "power" (Low Power Mode) independently of ATX.
        #expect(SettingsPage.matching("power", isATXAvailable: false).contains(.video))
    }

    #if os(macOS)
    @Test func hardwareVirtualStorageSectionHidesAllATXRowsWhenUnavailable() async throws {
        let msd = try JSONDecoder().decode(
            GLKVMMSDHardwareSummary.self,
            from: Data(#"{"enabled":true,"online":true,"busy":false,"drive":{"connected":false}}"#.utf8)
        )

        for unavailableState in [nil, ATXState(enabled: false, busy: false, poweredOn: nil)] {
            let section = HardwareVirtualStorageSection(msdSummary: msd, atxState: unavailableState)
            #expect(section.sectionTitle == "Virtual Storage")
            #expect(!section.showsATXPower)
            let texts = await renderedTexts(for: Form { section }.formStyle(.grouped))
            #expect(texts == ["Enabled"])
            #expect(!texts.contains(where: { $0.localizedCaseInsensitiveContains("ATX") }))
            #expect(!texts.contains(where: { $0.localizedCaseInsensitiveContains("Power LED") }))
            #expect(!texts.contains("Unavailable"))
        }

        let availableSection = HardwareVirtualStorageSection(
            msdSummary: msd,
            atxState: ATXState(enabled: true, busy: false, poweredOn: true)
        )
        #expect(availableSection.sectionTitle == "Virtual Storage & ATX Power")
        #expect(availableSection.showsATXPower)
        let availableTexts = await renderedTexts(for: Form { availableSection }.formStyle(.grouped))
        #expect(availableTexts.contains("On"))
        #expect(availableTexts.filter { $0 == "Enabled" }.count == 2)
    }

    @Test func webUISettingsPanelLoadInvokesATXCallbackAndUpdatesHardwarePage() async throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        StubATXProtocol.reset()
        let env = makeTestEnvironment()
        defer { env.defaults.removePersistentDomain(forName: env.suite) }

        let host = "settings-board.invalid"
        let client = try GLKVMClient(host: host, allowInsecureTLS: false, configuration: env.config)
        let device = KVMDevice(
            id: "dev-1",
            name: "Test KVM",
            host: host,
            port: 443,
            type: .glinetComet,
            authToken: "token",
            capabilities: [.videoStreaming, .keyboardInput, .mouseInput]
        )
        env.manager.connectedDevice = device
        env.manager.glkvmClient = client

        StubATXProtocol.setATXReply(.http(200, #"{"ok":true,"result":{"enabled":false,"busy":false}}"#), forHost: host)

        var updates: [(ATXState?, ObjectIdentifier)] = []
        var isPresented = true
        var page: SettingsPage = .hardware
        var selectedDevice: KVMDevice? = device

        let panel = WebUISettingsPanel(
            isPresented: Binding(get: { isPresented }, set: { isPresented = $0 }),
            page: Binding(get: { page }, set: { page = $0 }),
            settingsDevice: device,
            selectedDevice: Binding(get: { selectedDevice }, set: { selectedDevice = $0 }),
            isConnected: true,
            isConnecting: false,
            isRenderingPaused: false,
            onConnect: { _ in },
            onDisconnect: {},
            onReconnect: {},
            onForgetDevice: { _ in },
            onATXStateUpdate: { state, updatedClient in
                updates.append((state, ObjectIdentifier(updatedClient)))
            }
        )
        .environment(env.context.webRTCManager)
        .environment(env.context.inputManager)
        .environment(env.manager)
        .environment(env.context.powerProfile)

        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 756, height: 532),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: panel)
        window.contentView = hosting
        window.orderBack(nil)
        hosting.layoutSubtreeIfNeeded()
        defer { window.close() }

        try await waitUntil {
            pumpMainRunLoop()
            return updates.count == 1
        }
        #expect(updates[0].0 == ATXState(enabled: false, busy: false))
        #expect(updates[0].1 == ObjectIdentifier(client))

        try await waitUntil {
            pumpMainRunLoop()
            hosting.layoutSubtreeIfNeeded()
            return collectTexts(in: hosting).contains("Enabled")
        }
        let disabledTexts = collectTexts(in: hosting)
        #expect(disabledTexts.contains("Enabled"))
        #expect(!disabledTexts.contains(where: { $0.localizedCaseInsensitiveContains("ATX") }))
        #expect(!disabledTexts.contains("Power LED"))
        #expect(!disabledTexts.contains("Unavailable"))

        // Reload with ATX board enabled via client swap (re-running WebUISettingsPanel.load()).
        StubATXProtocol.setATXReply(.http(200, #"{"ok":true,"result":{"enabled":true,"busy":false,"power":"on"}}"#), forHost: host)
        let refreshedClient = try GLKVMClient(host: host, allowInsecureTLS: false, configuration: env.config)
        env.manager.glkvmClient = refreshedClient

        try await waitUntil {
            pumpMainRunLoop()
            return updates.count == 2
        }
        #expect(updates[1].0 == ATXState(enabled: true, busy: false, poweredOn: true))
        #expect(updates[1].1 == ObjectIdentifier(refreshedClient))

        try await waitUntil {
            pumpMainRunLoop()
            hosting.layoutSubtreeIfNeeded()
            return collectTexts(in: hosting).contains("On")
        }
    }

    private func pumpMainRunLoop(seconds: TimeInterval = 0.01) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private func renderedTexts<V: View>(for view: V) async -> [String] {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 520, height: 400),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: view)
        window.contentView = hosting
        window.orderBack(nil)
        defer { window.close() }
        for _ in 0..<5 {
            hosting.layoutSubtreeIfNeeded()
            pumpMainRunLoop(seconds: 0.02)
            try? await Task.sleep(for: .milliseconds(10))
        }
        return collectTexts(in: hosting)
    }

    private func collectTexts(in root: NSView) -> [String] {
        var result: [String] = []
        var visited = Set<ObjectIdentifier>()

        func walkView(_ view: NSView) {
            if let textField = view as? NSTextField, !textField.stringValue.isEmpty {
                result.append(textField.stringValue)
            }
            if let button = view as? NSButton, !button.title.isEmpty {
                result.append(button.title)
            }
            walkAccessibility(view)
            for subview in view.subviews {
                walkView(subview)
            }
        }

        func walkAccessibility(_ element: Any) {
            let obj = element as AnyObject
            let id = ObjectIdentifier(obj)
            guard visited.insert(id).inserted else { return }
            if let ax = element as? NSAccessibilityProtocol {
                if let label = ax.accessibilityLabel(), !label.isEmpty { result.append(label) }
                if let title = ax.accessibilityTitle(), !title.isEmpty { result.append(title) }
                if let value = ax.accessibilityValue() as? String, !value.isEmpty { result.append(value) }
                if let children = ax.accessibilityChildren() {
                    for child in children { walkAccessibility(child) }
                }
            }
        }

        walkView(root)
        return result
    }
    #endif
}
