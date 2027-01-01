#if os(macOS)
import AppKit
import Foundation
import OverlookDevice
import OverlookFoundation
import OverlookInput
import Security
import Testing

private actor InMemoryDeviceCredentials: DeviceCredentialStoring {
    private var values: [String: String] = [:]
    private(set) var deleted: [String] = []

    private func storageKey(_ kind: Kind, account: String) -> String {
        "\(kind.rawValue) \(account)"
    }

    func read(_ kind: Kind, account: String) -> String? {
        values[storageKey(kind, account: account)]
    }

    func save(_ value: String, as kind: Kind, account: String) -> Bool {
        values[storageKey(kind, account: account)] = value
        return true
    }

    func delete(_ kind: Kind, account: String) {
        let key = storageKey(kind, account: account)
        values.removeValue(forKey: key)
        deleted.append(key)
    }

    func accounts(of kind: Kind) -> Set<String> {
        let prefix = "\(kind.rawValue) "
        return Set(values.keys.compactMap { key in
            guard key.hasPrefix(prefix) else { return nil }
            return String(key.dropFirst(prefix.count))
        })
    }
}

/// Captures `/api/hid/events/send_key` HTTP fallback requests and `/api/system/get_config`.
private final class SimulatedHIDBoard: URLProtocol {
    struct KeyCall: Equatable {
        let key: String
        let state: Bool
    }

    struct HeldKeyRequest: @unchecked Sendable {
        let board: SimulatedHIDBoard
        func waitUntilStopped() async { await board.waitUntilStopped() }
        func replyOK() { board.replyOK() }
    }

    nonisolated(unsafe) static var keyCalls: [KeyCall] = []
    nonisolated(unsafe) static var deviceKeymap = "en-us"
    nonisolated(unsafe) static var failOnCallIndex: Int? = nil
    nonisolated(unsafe) static var holdKeyCallIndex: Int? = nil
    nonisolated(unsafe) static var heldKeyContinuation: AsyncStream<HeldKeyRequest>.Continuation?
    private let stopped = AsyncStream.makeStream(of: Void.self)

    static func reset() {
        keyCalls = []
        deviceKeymap = "en-us"
        failOnCallIndex = nil
        holdKeyCallIndex = nil
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {
        stopped.continuation.yield(())
        stopped.continuation.finish()
    }

    func waitUntilStopped() async {
        var signals = stopped.stream.makeAsyncIterator()
        let signal: Void? = await signals.next()
        #expect(signal != nil)
    }

    func replyOK() {
        send(status: 200, data: Data(#"{"ok":true,"result":{}}"#.utf8), url: request.url!)
    }

    override func startLoading() {
        let url = request.url!
        precondition(url.host == "remotelogin.invalid")
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)!

        if request.httpMethod == "GET" && url.path == "/api/system/get_config" {
            let body = Data(#"{"ok":true,"result":{"success":true,"config":{"keymap":"\#(Self.deviceKeymap)","is_absolute_mouse":true}}}"#.utf8)
            send(status: 200, data: body, url: url)
            return
        }

        if request.httpMethod == "POST" && url.path == "/api/hid/events/send_key" {
            let items = components.queryItems ?? []
            let key = items.first(where: { $0.name == "key" })?.value ?? ""
            let state = items.first(where: { $0.name == "state" })?.value == "true"
            let currentIndex = Self.keyCalls.count
            Self.keyCalls.append(KeyCall(key: key, state: state))
            if Self.holdKeyCallIndex == currentIndex {
                Self.heldKeyContinuation?.yield(HeldKeyRequest(board: self))
                return
            }
            if Self.failOnCallIndex == currentIndex {
                send(status: 500, data: Data(#"{"ok":false,"result":{"error_msg":"HID busy"}}"#.utf8), url: url)
            } else {
                send(status: 200, data: Data(#"{"ok":true,"result":{}}"#.utf8), url: url)
            }
            return
        }

        if request.httpMethod == "GET" && url.path == "/api/ws" {
            client!.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }

        preconditionFailure("Unexpected request \(request.httpMethod ?? "") \(url.path)")
    }

    private func send(status: Int, data: Data, url: URL) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: data)
        client!.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized)
struct RemoteLoginPasswordTests {
    private struct SimulatedHIDError: Error {}

    private struct KeyAction: Equatable {
        let key: String
        let state: Bool
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func keychainIsolationDispatchCancellationCleanupAndGuards() async throws {
        let pasteboardCountBefore = NSPasteboard.general.changeCount

        await checkSeparateKeychainStorage()
        try await checkPasswordDispatchSequences()
        try await checkCancellationAndErrorCleanup()
        try await checkHTTPFallbackAndGuards()

        #expect(NSPasteboard.general.changeCount == pasteboardCountBefore,
                "NSPasteboard.general must never be touched during remote login password tests")
    }

    @MainActor private func checkSeparateKeychainStorage() async {
        let store = InMemoryDeviceCredentials()
        let suite = "Overlook.RemoteLoginIsolation.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(DeviceCredentialStore.Kind.remoteLoginPassword.rawValue == "remote-login-password")
        let keychain = DeviceCredentialStore()
        func service(_ kind: DeviceCredentialStore.Kind) -> String {
            keychain.baseQuery(kind, account: "host:443", dataProtection: true)[kSecAttrService as String] as! String
        }
        #expect(service(.remoteLoginPassword).hasSuffix(".remote-login-password"))
        #expect(service(.remoteLoginPassword) != service(.password))
        #expect(service(.remoteLoginPassword) != service(.authToken))
        #expect(DeviceCredentialStore.Kind.remoteLoginPassword.label(for: "host:443")
                != DeviceCredentialStore.Kind.password.label(for: "host:443"))

        let manager = KVMDeviceManager(deviceDefaults: defaults, credentials: store)
        let device = manager.saveManualDevice(host: "remotelogin.invalid", port: 443)
        let account = "remotelogin.invalid:443"

        // Seed KVM admin password and auth token independently.
        _ = await store.save("kvm-admin-pw", as: .password, account: account)
        _ = await store.save("session-tok", as: .authToken, account: account)

        let remoteSecret = "  OsPass#99  "
        let saved = await manager.saveRemoteLoginPassword(remoteSecret, for: device)
        #expect(saved)
        #expect(manager.hasSavedRemoteLoginPassword(for: device))
        let readRemote = await manager.savedRemoteLoginPassword(for: device)
        #expect(readRemote == remoteSecret)

        // KVM password and auth token stay isolated and untouched.
        let adminPW = await store.read(.password, account: account)
        let token = await store.read(.authToken, account: account)
        #expect(adminPW == "kvm-admin-pw" && token == "session-tok")

        // Password never enters UserDefaults.
        for (_, value) in defaults.dictionaryRepresentation() {
            let serialized = String(describing: value)
            #expect(!serialized.contains(remoteSecret))
        }

        await manager.forgetRemoteLoginPassword(for: device).value
        #expect(!manager.hasSavedRemoteLoginPassword(for: device))
        let afterForget = await manager.savedRemoteLoginPassword(for: device)
        #expect(afterForget == nil)
        let adminAfter = await store.read(.password, account: account)
        let tokenAfter = await store.read(.authToken, account: account)
        #expect(adminAfter == "kvm-admin-pw" && tokenAfter == "session-tok")
    }

    @MainActor private func checkPasswordDispatchSequences() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SimulatedHIDBoard.self]
        let client = try GLKVMClient(host: "remotelogin.invalid", allowInsecureTLS: false, configuration: config)
        let input = InputManager()
        input.setGLKVMClient(client)

        func runDispatch(_ password: String, layout: KeyboardLayoutKind?, pressReturn: Bool) async -> [KeyAction] {
            var actions: [KeyAction] = []
            let task = input.startTypingPassword(
                password,
                layout: layout,
                pressReturn: pressReturn,
                client: client,
                stillActive: { true },
                dispatchKey: { key, state in
                    #expect(input.pasteProgress == nil)
                    actions.append(KeyAction(key: key, state: state))
                }
            )
            #expect(task != nil && input.isTypingPassword)
            await task?.value
            #expect(!input.isTypingPassword && input.pasteProgress == nil)
            return actions
        }

        // 1. QWERTY Shift bracketing + leading/trailing spaces preserved verbatim + pressReturn false.
        let qwertyActions = await runDispatch(" Ab; ", layout: .qwertyUS, pressReturn: false)
        #expect(input.pasteErrorMessage == nil)
        #expect(qwertyActions == [
            KeyAction(key: "Space", state: true), KeyAction(key: "Space", state: false),
            KeyAction(key: "ShiftLeft", state: true),
            KeyAction(key: "KeyA", state: true), KeyAction(key: "KeyA", state: false),
            KeyAction(key: "ShiftLeft", state: false),
            KeyAction(key: "KeyB", state: true), KeyAction(key: "KeyB", state: false),
            KeyAction(key: "Semicolon", state: true), KeyAction(key: "Semicolon", state: false),
            KeyAction(key: "Space", state: true), KeyAction(key: "Space", state: false),
        ])

        // 2. Colemak mapping + pressReturn true appends Enter.
        let colemakActions = await runDispatch("Oe:", layout: .colemak, pressReturn: true)
        #expect(input.pasteErrorMessage == nil)
        #expect(colemakActions == [
            KeyAction(key: "ShiftLeft", state: true),
            KeyAction(key: "Semicolon", state: true), KeyAction(key: "Semicolon", state: false),
            KeyAction(key: "ShiftLeft", state: false),
            KeyAction(key: "KeyK", state: true), KeyAction(key: "KeyK", state: false),
            KeyAction(key: "ShiftLeft", state: true),
            KeyAction(key: "KeyP", state: true), KeyAction(key: "KeyP", state: false),
            KeyAction(key: "ShiftLeft", state: false),
            KeyAction(key: "Enter", state: true), KeyAction(key: "Enter", state: false),
        ])

        let polishActions = await runDispatch("Ś", layout: .colemakPL, pressReturn: false)
        #expect(polishActions == [
            KeyAction(key: "AltRight", state: true), KeyAction(key: "ShiftLeft", state: true),
            KeyAction(key: "KeyD", state: true), KeyAction(key: "KeyD", state: false),
            KeyAction(key: "ShiftLeft", state: false), KeyAction(key: "AltRight", state: false),
        ])

        // 3. Unmapped characters reject with non-secret error and send zero keystrokes.
        let secretWithEmoji = "secret🔒pw"
        let emojiActions = await runDispatch(secretWithEmoji, layout: .qwertyUS, pressReturn: true)
        #expect(emojiActions.isEmpty)
        #expect(input.pasteProgress == nil)
        #expect(input.pasteErrorMessage != nil)
        #expect(!input.pasteErrorMessage!.contains(secretWithEmoji))
        input.pasteErrorMessage = nil

        let unsupportedLayoutSecret = "secret123"
        let deActions = await runDispatch(unsupportedLayoutSecret, layout: .deviceKeymap("de"), pressReturn: false)
        #expect(deActions.isEmpty)
        #expect(input.pasteErrorMessage != nil)
        #expect(!input.pasteErrorMessage!.contains(unsupportedLayoutSecret))
        input.pasteErrorMessage = nil
    }

    @MainActor private func checkCancellationAndErrorCleanup() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SimulatedHIDBoard.self]
        let client = try GLKVMClient(host: "remotelogin.invalid", allowInsecureTLS: false, configuration: config)
        let input = InputManager()
        input.setGLKVMClient(client)

        // 1. Mid-stroke cancellation releases currently pressed key + ShiftLeft cleanly.
        var cancelActions: [KeyAction] = []
        var onBPress: CheckedContinuation<Void, Never>?

        let cancelTask = input.startTypingPassword(
            "aB",
            layout: .qwertyUS,
            pressReturn: true,
            client: client,
            stillActive: { true },
            dispatchKey: { key, state in
                cancelActions.append(KeyAction(key: key, state: state))
                if key == "KeyB" && state {
                    onBPress?.resume()
                    onBPress = nil
                    try await Task.sleep(for: .seconds(10))
                }
            }
        )
        await withCheckedContinuation { cont in
            onBPress = cont
        }
        input.cancelPaste()
        await cancelTask?.value
        // Allow cleanup task scheduled during catch to execute on MainActor.
        await Task.yield()
        await Task.yield()

        #expect(input.pasteProgress == nil)
        #expect(input.pasteErrorMessage == nil)
        #expect(cancelActions == [
            KeyAction(key: "KeyA", state: true),
            KeyAction(key: "KeyA", state: false),
            KeyAction(key: "ShiftLeft", state: true),
            KeyAction(key: "KeyB", state: true),
            KeyAction(key: "KeyB", state: false),
            KeyAction(key: "ShiftLeft", state: false),
        ])

        // Losing viewer focus while Shift is being sent releases it without pressing the letter.
        var focusActions: [KeyAction] = []
        var viewerFocused = true
        let focusTask = input.startTypingPassword(
            "Ab",
            layout: .qwertyUS,
            pressReturn: true,
            client: client,
            stillActive: { viewerFocused },
            dispatchKey: { key, state in
                focusActions.append(KeyAction(key: key, state: state))
                if key == "ShiftLeft" && state { viewerFocused = false }
            }
        )
        await focusTask?.value
        await Task.yield()
        await Task.yield()
        #expect(!input.isTypingPassword && input.pasteErrorMessage == nil)
        #expect(focusActions == [KeyAction(key: "ShiftLeft", state: true), KeyAction(key: "ShiftLeft", state: false)])

        // 2. Mid-stroke HID error aborts immediately without retry, sets non-secret error,
        // keeps pasteProgress nil, and releases held key + ShiftLeft.
        var errorActions: [KeyAction] = []
        let secret = "aBcDef"
        let errorTask = input.startTypingPassword(
            secret,
            layout: .qwertyUS,
            pressReturn: true,
            client: client,
            stillActive: { true },
            dispatchKey: { key, state in
                errorActions.append(KeyAction(key: key, state: state))
                if key == "KeyB" && state {
                    throw SimulatedHIDError()
                }
            }
        )
        await errorTask?.value
        await Task.yield()
        await Task.yield()

        #expect(input.pasteProgress == nil)
        #expect(input.pasteErrorMessage != nil)
        #expect(!input.pasteErrorMessage!.contains(secret))
        #expect(errorActions == [
            KeyAction(key: "KeyA", state: true),
            KeyAction(key: "KeyA", state: false),
            KeyAction(key: "ShiftLeft", state: true),
            KeyAction(key: "KeyB", state: true),
            KeyAction(key: "KeyB", state: false),
            KeyAction(key: "ShiftLeft", state: false),
        ])
        input.pasteErrorMessage = nil
    }

    @MainActor private func checkHTTPFallbackAndGuards() async throws {
        let heldStream = AsyncStream.makeStream(of: SimulatedHIDBoard.HeldKeyRequest.self)
        SimulatedHIDBoard.heldKeyContinuation = heldStream.continuation
        defer { SimulatedHIDBoard.heldKeyContinuation = nil }

        SimulatedHIDBoard.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SimulatedHIDBoard.self]
        let client = try GLKVMClient(host: "remotelogin.invalid", allowInsecureTLS: false, configuration: config)
        let device = KVMDevice(
            id: "saved-rl",
            name: "Remote Login",
            host: "remotelogin.invalid",
            port: 443,
            type: .glinetComet,
            authToken: "",
            capabilities: [],
            pasteKeymap: "colemak"
        )

        let input = InputManager()
        input.setTransportMode(.webRTC)
        input.setGLKVMClient(client)
        input.setKeyboardDevice(device)

        input.typeRemoteLoginPassword(
            for: device,
            password: " e ",
            pressReturn: true,
            client: client,
            stillActive: { true }
        )
        while input.isPasteInProgress {
            await Task.yield()
        }
        #expect(input.pasteProgress == nil)
        #expect(input.pasteErrorMessage == nil)
        #expect(SimulatedHIDBoard.keyCalls == [
            SimulatedHIDBoard.KeyCall(key: "Space", state: true),
            SimulatedHIDBoard.KeyCall(key: "Space", state: false),
            SimulatedHIDBoard.KeyCall(key: "KeyK", state: true),
            SimulatedHIDBoard.KeyCall(key: "KeyK", state: false),
            SimulatedHIDBoard.KeyCall(key: "Space", state: true),
            SimulatedHIDBoard.KeyCall(key: "Space", state: false),
            SimulatedHIDBoard.KeyCall(key: "Enter", state: true),
            SimulatedHIDBoard.KeyCall(key: "Enter", state: false),
        ])

        // Mid-stroke HTTP 500 via URLProtocol aborts without retry and releases held ShiftLeft.
        SimulatedHIDBoard.reset()
        SimulatedHIDBoard.failOnCallIndex = 1 // Fail on "KeyA" press while ShiftLeft is held.
        let httpSecret = "Abc"
        input.typeRemoteLoginPassword(
            for: device,
            password: httpSecret,
            pressReturn: true,
            client: client,
            stillActive: { true }
        )
        while input.isPasteInProgress || SimulatedHIDBoard.keyCalls.count < 4 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(input.pasteProgress == nil)
        #expect(input.pasteErrorMessage != nil)
        #expect(!input.pasteErrorMessage!.contains(httpSecret))
        #expect(SimulatedHIDBoard.keyCalls == [
            SimulatedHIDBoard.KeyCall(key: "ShiftLeft", state: true),
            SimulatedHIDBoard.KeyCall(key: "KeyA", state: true),
            SimulatedHIDBoard.KeyCall(key: "KeyA", state: false),
            SimulatedHIDBoard.KeyCall(key: "ShiftLeft", state: false),
        ])

        // Guards: error set, viewOnly, empty password, disconnected/mismatched client, busy.
        SimulatedHIDBoard.reset()
        // 1. pasteErrorMessage non-nil blocks typing.
        input.typeRemoteLoginPassword(for: device, password: "abc", pressReturn: false, client: client, stillActive: { true })
        #expect(!input.isPasteInProgress)
        input.pasteErrorMessage = nil

        // 2. View Only blocks typing.
        input.setViewOnly(true)
        input.typeRemoteLoginPassword(for: device, password: "abc", pressReturn: false, client: client, stillActive: { true })
        #expect(!input.isPasteInProgress)
        input.setViewOnly(false)

        // 3. Empty password blocks typing.
        input.typeRemoteLoginPassword(for: device, password: "", pressReturn: true, client: client, stillActive: { true })
        #expect(!input.isPasteInProgress)

        // 4. Mismatched or disconnected client blocks typing.
        let otherClient = try GLKVMClient(host: "other.invalid", allowInsecureTLS: false, configuration: config)
        input.typeRemoteLoginPassword(for: device, password: "abc", pressReturn: false, client: otherClient, stillActive: { true })
        #expect(!input.isPasteInProgress)

        // 5. Busy (paste/typing already in progress) blocks concurrent typing.
        var holdCont: CheckedContinuation<Void, Never>?
        var onHoldStarted: CheckedContinuation<Void, Never>?
        let blockingTask = input.startTypingPassword(
            "a",
            layout: .qwertyUS,
            pressReturn: false,
            client: client,
            stillActive: { true },
            dispatchKey: { _, state in
                if state {
                    onHoldStarted?.resume()
                    onHoldStarted = nil
                    await withCheckedContinuation { holdCont = $0 }
                }
            }
        )
        #expect(blockingTask != nil && input.isPasteInProgress)
        await withCheckedContinuation { onHoldStarted = $0 }
        input.typeRemoteLoginPassword(for: device, password: "xyz", pressReturn: false, client: client, stillActive: { true })
        #expect(SimulatedHIDBoard.keyCalls.isEmpty)
        holdCont?.resume()
        holdCont = nil
        await blockingTask?.value

        // 6. Regression: stillActive turns false mid-stroke while client remains connected ->
        // uncancelled cleanup Task still releases both held key and ShiftLeft (and stops before next char).
        SimulatedHIDBoard.reset()
        SimulatedHIDBoard.holdKeyCallIndex = 1 // Hold on KeyA press while ShiftLeft is held.
        var heldRequests = heldStream.stream.makeAsyncIterator()
        let qwertyDevice = KVMDevice(
            id: "saved-rl-qwerty",
            name: "Remote Login QWERTY",
            host: "remotelogin.invalid",
            port: 443,
            type: .glinetComet,
            authToken: "",
            capabilities: [],
            pasteKeymap: "en-us"
        )
        input.setKeyboardDevice(qwertyDevice)

        var sessionActive = true
        input.typeRemoteLoginPassword(
            for: qwertyDevice,
            password: "Ab",
            pressReturn: true,
            client: client,
            stillActive: { sessionActive }
        )
        let heldKeyA = await heldRequests.next()!
        #expect(SimulatedHIDBoard.keyCalls == [
            SimulatedHIDBoard.KeyCall(key: "ShiftLeft", state: true),
            SimulatedHIDBoard.KeyCall(key: "KeyA", state: true),
        ])
        // Simulate View Only / overlay / focus loss turning stillActive false while glkvmClient stays connected.
        sessionActive = false
        input.cancelPaste()
        await heldKeyA.waitUntilStopped()
        while SimulatedHIDBoard.keyCalls.count < 4 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(input.pasteProgress == nil && input.pasteErrorMessage == nil)
        #expect(SimulatedHIDBoard.keyCalls == [
            SimulatedHIDBoard.KeyCall(key: "ShiftLeft", state: true),
            SimulatedHIDBoard.KeyCall(key: "KeyA", state: true),
            SimulatedHIDBoard.KeyCall(key: "KeyA", state: false),
            SimulatedHIDBoard.KeyCall(key: "ShiftLeft", state: false),
        ])

        // Also when stillActive turns false mid-stroke without explicit cancelPaste(), the in-flight
        // stroke completes its own release and stops before typing 'b' or 'Enter'.
        SimulatedHIDBoard.reset()
        SimulatedHIDBoard.holdKeyCallIndex = 1
        sessionActive = true
        input.typeRemoteLoginPassword(
            for: qwertyDevice,
            password: "Ab",
            pressReturn: true,
            client: client,
            stillActive: { sessionActive }
        )
        let heldKeyA2 = await heldRequests.next()!
        sessionActive = false
        heldKeyA2.replyOK()
        while input.isPasteInProgress || SimulatedHIDBoard.keyCalls.count < 4 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(input.pasteProgress == nil && input.pasteErrorMessage == nil)
        #expect(SimulatedHIDBoard.keyCalls == [
            SimulatedHIDBoard.KeyCall(key: "ShiftLeft", state: true),
            SimulatedHIDBoard.KeyCall(key: "KeyA", state: true),
            SimulatedHIDBoard.KeyCall(key: "KeyA", state: false),
            SimulatedHIDBoard.KeyCall(key: "ShiftLeft", state: false),
        ])

        // 7. Disconnected client (nil) blocks typing.
        SimulatedHIDBoard.reset()
        input.setGLKVMClient(nil)
        input.typeRemoteLoginPassword(for: device, password: "abc", pressReturn: false, client: client, stillActive: { true })
        #expect(!input.isPasteInProgress)
        #expect(SimulatedHIDBoard.keyCalls.isEmpty)
    }
}
#endif
