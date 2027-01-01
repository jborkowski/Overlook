#if os(macOS)
import AppKit
import Carbon
import Foundation
import Network
import OverlookDevice
import OverlookFoundation
@testable import OverlookInput
import Testing

/// Captures `/api/hid/print` and `/api/system/get_config` requests in memory.
private final class SimulatedPasteBoard: URLProtocol {
    struct PrintRequest: Equatable {
        let query: String
        let body: String
    }

    private static let printRequestsLock = NSLock()
    nonisolated(unsafe) private static var _printRequests: [PrintRequest] = []
    static var printRequests: [PrintRequest] {
        get { printRequestsLock.withLock { _printRequests } }
        set { printRequestsLock.withLock { _printRequests = newValue } }
    }
    private static func appendPrintRequest(_ request: PrintRequest) {
        printRequestsLock.withLock { _printRequests.append(request) }
    }
    nonisolated(unsafe) static var deviceKeymap = "en-us"

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        precondition(url.host == "mapping.invalid")
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let bodyData: Data
        switch (request.httpMethod, url.path) {
        case ("GET", "/api/system/get_config"):
            bodyData = Data(#"{"ok":true,"result":{"success":true,"config":{"keymap":"\#(Self.deviceKeymap)","is_absolute_mouse":true}}}"#.utf8)
        case ("POST", "/api/hid/print"):
            let payload = String(decoding: readBody(from: request), as: UTF8.self)
            Self.appendPrintRequest(PrintRequest(query: url.query ?? "", body: payload))
            bodyData = Data(#"{"ok":true,"result":{}}"#.utf8)
        case ("POST", "/api/hid/events/send_shortcut"):
            Self.appendPrintRequest(PrintRequest(query: url.query?.removingPercentEncoding ?? "", body: ""))
            bodyData = Data(#"{"ok":true,"result":{}}"#.utf8)
        case ("GET", "/api/ws"):
            client!.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        default:
            preconditionFailure("Unexpected request \(request.httpMethod ?? "") \(url.path)")
        }
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: bodyData)
        client!.urlProtocolDidFinishLoading(self)
    }

    private func readBody(from request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

/// Minimal local WebSocket listener to capture binary HID frames.
private final class LocalHIDWebSocketServer: @unchecked Sendable {
    struct KeyFrame: Equatable, Sendable {
        let key: String
        let isDown: Bool
    }

    private let listener: NWListener
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var frames: [Data] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var connectionWaiters: [CheckedContinuation<Void, Never>] = []

    var port: UInt16? { listener.port?.rawValue }

    init?(port: NWEndpoint.Port = 8080) async {
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        params.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: params, on: port) else {
            return nil
        }
        self.listener = listener

        let ready = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            final class Once: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                func resume(_ continuation: CheckedContinuation<Bool, Never>, _ value: Bool) {
                    lock.lock()
                    let shouldResume = !done
                    done = true
                    lock.unlock()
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
            listener.start(queue: .global(qos: .userInitiated))
        }
        guard ready else {
            listener.cancel()
            return nil
        }
    }

    private func accept(_ conn: NWConnection) {
        let toWake: [CheckedContinuation<Void, Never>] = lock.withLock {
            connections.append(conn)
            let w = connectionWaiters
            connectionWaiters.removeAll()
            return w
        }
        toWake.forEach { $0.resume() }
        conn.start(queue: .global(qos: .userInitiated))
        receiveNext(on: conn)
    }

    func waitForConnection() async {
        let connected = lock.withLock { !connections.isEmpty }
        if connected { return }
        await withCheckedContinuation { continuation in
            lock.withLock {
                if !connections.isEmpty {
                    continuation.resume()
                } else {
                    connectionWaiters.append(continuation)
                }
            }
        }
    }

    private func receiveNext(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            if let data, !data.isEmpty,
               let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata,
               meta.opcode == .binary {
                self.record(data)
            }
            if error == nil {
                self.receiveNext(on: conn)
            }
        }
    }

    private func record(_ frame: Data) {
        let toWake: [CheckedContinuation<Void, Never>] = lock.withLock {
            frames.append(frame)
            let w = waiters
            waiters.removeAll()
            return w
        }
        toWake.forEach { $0.resume() }
    }

    func waitForFrames(count: Int) async -> [KeyFrame] {
        func isKeyFrame(_ data: Data) -> Bool { data.count >= 2 && data.first == 0x01 }
        let captured = await waitForFrames { $0.filter(isKeyFrame).count >= count }
        return captured.filter(isKeyFrame).map {
            KeyFrame(key: String(decoding: $0.dropFirst(2), as: UTF8.self), isDown: $0[1] == 0x01)
        }
    }

    func waitForFrames(before marker: Data) async -> [Data] {
        let captured = await waitForFrames { $0.contains(marker) }
        return Array(captured.prefix { $0 != marker })
    }

    private func waitForFrames(until isComplete: ([Data]) -> Bool) async -> [Data] {
        while true {
            let current = lock.withLock { frames }
            if isComplete(current) { return current }
            await withCheckedContinuation { continuation in
                lock.withLock {
                    if isComplete(frames) {
                        continuation.resume()
                    } else {
                        waiters.append(continuation)
                    }
                }
            }
        }
    }

    func clearFrames() {
        lock.withLock { frames.removeAll() }
    }

    func stop() {
        listener.cancel()
        let conns = lock.withLock {
            let c = connections
            connections.removeAll()
            return c
        }
        conns.forEach { $0.cancel() }
    }
}

@Suite(.serialized)
struct KeyboardMappingTests {
    @Test func characterToHIDMapping() {
        // Complete Colemak <-> QWERTY physical-key bijection for all 17 remapped keys.
        let remappedPairs: [(Character, Character, String)] = [
            ("e", "E", "KeyK"),
            ("r", "R", "KeyS"),
            ("t", "T", "KeyF"),
            ("y", "Y", "KeyO"),
            ("u", "U", "KeyI"),
            ("i", "I", "KeyL"),
            ("o", "O", "Semicolon"),
            ("p", "P", "KeyR"),
            ("s", "S", "KeyD"),
            ("d", "D", "KeyG"),
            ("f", "F", "KeyE"),
            ("g", "G", "KeyT"),
            ("j", "J", "KeyY"),
            ("k", "K", "KeyN"),
            ("l", "L", "KeyU"),
            ("n", "N", "KeyJ"),
            (";", ":", "KeyP"),
        ]
        for (lower, upper, colemakPhysicalKey) in remappedPairs {
            #expect(KeyboardLayoutMapper.hidStroke(for: lower, layout: .colemak)
                    == HIDKeyStroke(key: colemakPhysicalKey, shift: false))
            #expect(KeyboardLayoutMapper.hidStroke(for: upper, layout: .colemak)
                    == HIDKeyStroke(key: colemakPhysicalKey, shift: true))
        }

        // Unchanged letters stay on their standard QWERTY physical keys in both layouts.
        let unchangedLetters: [(Character, Character, String)] = [
            ("a", "A", "KeyA"), ("b", "B", "KeyB"), ("c", "C", "KeyC"),
            ("h", "H", "KeyH"), ("m", "M", "KeyM"), ("q", "Q", "KeyQ"),
            ("v", "V", "KeyV"), ("w", "W", "KeyW"), ("x", "X", "KeyX"),
            ("z", "Z", "KeyZ"),
        ]
        for (lower, upper, hidKey) in unchangedLetters {
            #expect(KeyboardLayoutMapper.hidStroke(for: lower, layout: .qwertyUS) == HIDKeyStroke(key: hidKey, shift: false))
            #expect(KeyboardLayoutMapper.hidStroke(for: upper, layout: .qwertyUS) == HIDKeyStroke(key: hidKey, shift: true))
            #expect(KeyboardLayoutMapper.hidStroke(for: lower, layout: .colemak) == HIDKeyStroke(key: hidKey, shift: false))
            #expect(KeyboardLayoutMapper.hidStroke(for: upper, layout: .colemak) == HIDKeyStroke(key: hidKey, shift: true))
        }

        // QWERTY letter expectations for the 16 remapped letters + semicolon.
        let qwertyRemapped: [(Character, Character, String)] = [
            ("e", "E", "KeyE"), ("r", "R", "KeyR"), ("t", "T", "KeyT"), ("y", "Y", "KeyY"),
            ("u", "U", "KeyU"), ("i", "I", "KeyI"), ("o", "O", "KeyO"), ("p", "P", "KeyP"),
            ("s", "S", "KeyS"), ("d", "D", "KeyD"), ("f", "F", "KeyF"), ("g", "G", "KeyG"),
            ("j", "J", "KeyJ"), ("k", "K", "KeyK"), ("l", "L", "KeyL"), ("n", "N", "KeyN"),
            (";", ":", "Semicolon"),
        ]
        for (lower, upper, qwertyKey) in qwertyRemapped {
            #expect(KeyboardLayoutMapper.hidStroke(for: lower, layout: .qwertyUS) == HIDKeyStroke(key: qwertyKey, shift: false))
            #expect(KeyboardLayoutMapper.hidStroke(for: upper, layout: .qwertyUS) == HIDKeyStroke(key: qwertyKey, shift: true))
        }

        // Digits, space, newline, tab, and all remaining unshifted/shifted punctuation match across layouts.
        let sharedChars: [(Character, String, Bool)] = [
            (" ", "Space", false), ("\t", "Tab", false), ("\n", "Enter", false),
            ("1", "Digit1", false), ("!", "Digit1", true),
            ("2", "Digit2", false), ("@", "Digit2", true),
            ("3", "Digit3", false), ("#", "Digit3", true),
            ("4", "Digit4", false), ("$", "Digit4", true),
            ("5", "Digit5", false), ("%", "Digit5", true),
            ("6", "Digit6", false), ("^", "Digit6", true),
            ("7", "Digit7", false), ("&", "Digit7", true),
            ("8", "Digit8", false), ("*", "Digit8", true),
            ("9", "Digit9", false), ("(", "Digit9", true),
            ("0", "Digit0", false), (")", "Digit0", true),
            ("`", "Backquote", false), ("~", "Backquote", true),
            ("-", "Minus", false), ("_", "Minus", true),
            ("=", "Equal", false), ("+", "Equal", true),
            ("[", "BracketLeft", false), ("{", "BracketLeft", true),
            ("]", "BracketRight", false), ("}", "BracketRight", true),
            ("\\", "Backslash", false), ("|", "Backslash", true),
            ("'", "Quote", false), ("\"", "Quote", true),
            (",", "Comma", false), ("<", "Comma", true),
            (".", "Period", false), (">", "Period", true),
            ("/", "Slash", false), ("?", "Slash", true),
        ]
        for (char, key, shift) in sharedChars {
            let expected = HIDKeyStroke(key: key, shift: shift)
            #expect(KeyboardLayoutMapper.hidStroke(for: char, layout: .qwertyUS) == expected)
            #expect(KeyboardLayoutMapper.hidStroke(for: char, layout: .colemak) == expected)
        }

        // Every printable ASCII scalar + \n + \t maps to a unique HIDKeyStroke in each layout.
        var allChars: [Character] = ["\n", "\t"]
        for scalar in 0x20...0x7E {
            allChars.append(Character(UnicodeScalar(scalar)!))
        }
        #expect(allChars.count == 97)
        let qwertyStrokes = KeyboardLayoutMapper.hidStrokes(for: String(allChars), layout: .qwertyUS)!
        let colemakStrokes = KeyboardLayoutMapper.hidStrokes(for: String(allChars), layout: .colemak)!
        #expect(Set(qwertyStrokes).count == 97)
        #expect(Set(colemakStrokes).count == 97)

        // Unmapped characters and unsupported device keymaps return nil.
        for bad in ["é", "€", "🔒", "\r"] {
            #expect(KeyboardLayoutMapper.hidStrokes(for: bad, layout: .qwertyUS) == nil)
            #expect(KeyboardLayoutMapper.hidStrokes(for: bad, layout: .colemak) == nil)
        }
        #expect(KeyboardLayoutMapper.hidStroke(for: "a", layout: .deviceKeymap("de")) == nil)
        #expect(KeyboardLayoutMapper.hidStrokes(for: "abc", layout: .deviceKeymap("fr")) == nil)
    }

    @Test func polishColemak() {
        let keys = ["KeyA", "KeyC", "KeyK", "KeyU", "KeyJ", "Semicolon", "KeyD", "KeyX", "KeyZ"]
        let lower = "ąćęłńóśźż"
        #expect(KeyboardLayoutMapper.hidStrokes(for: lower, layout: .colemakPL)?.map(\.keys) ==
                keys.map { ["AltRight", $0] })
        #expect(KeyboardLayoutMapper.hidStrokes(for: lower.uppercased(), layout: .colemakPL)?.map(\.keys) ==
                keys.map { ["AltRight", "ShiftLeft", $0] })
        #expect(KeyboardLayoutMapper.hidStrokes(for: lower, layout: .colemak) == nil)
    }

    @Test func hidPrintPayload() {
        let cases: [(input: String, keymap: String?, expectedText: String, expectedKeymap: String?)] = [
            ("hello", "colemak", "hkuu;", "en-us"),
            ("Order: 123!", "colemak", ":sgksP 123!", "en-us"),
            ("  Leading & trailing; ", "en-us-colemak", "  Ukagljt & fsaluljtp ", "en-us"),
            ("hello", " Colemak ", "hkuu;", "en-us"),
            ("hello", "en-us", "hello", "en-us"),
            ("hello", nil, "hello", nil),
            ("hello", "de", "hello", "de"),
        ]
        for entry in cases {
            let result = KeyboardLayoutMapper.hidPrintPayload(for: entry.input, remoteKeymap: entry.keymap)
            #expect(result.text == entry.expectedText && result.keymap == entry.expectedKeymap,
                    "Expected (\(entry.expectedText), \(String(describing: entry.expectedKeymap))), got \(result)")
        }

        // Round-trip invariant: decoding the emitted en-us characters as QWERTY physical keys
        // equals the Colemak HID strokes of the original printable ASCII string.
        var printable = "\t\n"
        for scalar in 0x20...0x7E { printable.append(Character(UnicodeScalar(scalar)!)) }
        let payload = KeyboardLayoutMapper.hidPrintPayload(for: printable, remoteKeymap: "colemak")
        #expect(payload.keymap == "en-us")
        let emittedAsQWERTY = KeyboardLayoutMapper.hidStrokes(for: payload.text, layout: .qwertyUS)
        let originalAsColemak = KeyboardLayoutMapper.hidStrokes(for: printable, layout: .colemak)
        #expect(emittedAsQWERTY == originalAsColemak)
    }

    @Test func liveHIDKeyName() {
        let crossMappings: [(code: Int, physical: String, colemakToQwerty: String, qwertyToColemak: String)] = [
            (kVK_ANSI_E, "KeyE", "KeyF", "KeyK"),
            (kVK_ANSI_R, "KeyR", "KeyP", "KeyS"),
            (kVK_ANSI_T, "KeyT", "KeyG", "KeyF"),
            (kVK_ANSI_Y, "KeyY", "KeyJ", "KeyO"),
            (kVK_ANSI_U, "KeyU", "KeyL", "KeyI"),
            (kVK_ANSI_I, "KeyI", "KeyU", "KeyL"),
            (kVK_ANSI_O, "KeyO", "KeyY", "Semicolon"),
            (kVK_ANSI_P, "KeyP", "Semicolon", "KeyR"),
            (kVK_ANSI_S, "KeyS", "KeyR", "KeyD"),
            (kVK_ANSI_D, "KeyD", "KeyS", "KeyG"),
            (kVK_ANSI_F, "KeyF", "KeyT", "KeyE"),
            (kVK_ANSI_G, "KeyG", "KeyD", "KeyT"),
            (kVK_ANSI_J, "KeyJ", "KeyN", "KeyY"),
            (kVK_ANSI_K, "KeyK", "KeyE", "KeyN"),
            (kVK_ANSI_L, "KeyL", "KeyI", "KeyU"),
            (kVK_ANSI_Semicolon, "Semicolon", "KeyO", "KeyP"),
            (kVK_ANSI_N, "KeyN", "KeyK", "KeyJ"),
        ]

        // 1. (colemak, colemak) -> direct physical keycodes pass through unchanged.
        for item in crossMappings {
            #expect(KeyboardLayoutMapper.liveHIDKeyName(
                forMacKeyCode: UInt16(item.code),
                physicalHIDKey: item.physical,
                localLayout: .colemak,
                remoteLayout: .colemak
            ) == item.physical)
        }
        #expect(KeyboardLayoutMapper.liveHIDKeyName(forMacKeyCode: UInt16(kVK_ANSI_S), physicalHIDKey: "KeyS", localLayout: .colemak, remoteLayout: .colemak) == "KeyS")
        #expect(KeyboardLayoutMapper.liveHIDKeyName(forMacKeyCode: UInt16(kVK_ANSI_K), physicalHIDKey: "KeyK", localLayout: .colemak, remoteLayout: .colemak) == "KeyK")
        #expect(KeyboardLayoutMapper.liveHIDKeyName(forMacKeyCode: UInt16(kVK_ANSI_Semicolon), physicalHIDKey: "Semicolon", localLayout: .colemak, remoteLayout: .colemak) == "Semicolon")
        #expect(KeyboardLayoutMapper.liveHIDKeyName(forMacKeyCode: UInt16(kVK_ANSI_P), physicalHIDKey: "KeyP", localLayout: .colemak, remoteLayout: .colemak) == "KeyP")

        // 2. (qwerty, qwerty) -> physical keycodes pass through unchanged.
        for item in crossMappings {
            #expect(KeyboardLayoutMapper.liveHIDKeyName(
                forMacKeyCode: UInt16(item.code),
                physicalHIDKey: item.physical,
                localLayout: .qwertyUS,
                remoteLayout: .qwertyUS
            ) == item.physical)
        }

        // 3. (colemak, qwerty) -> Colemak physical key translated to QWERTY physical key.
        for item in crossMappings {
            #expect(KeyboardLayoutMapper.liveHIDKeyName(
                forMacKeyCode: UInt16(item.code),
                physicalHIDKey: item.physical,
                localLayout: .colemak,
                remoteLayout: .qwertyUS
            ) == item.colemakToQwerty)
        }

        // 4. (qwerty, colemak) -> QWERTY physical key translated to Colemak physical key.
        for item in crossMappings {
            #expect(KeyboardLayoutMapper.liveHIDKeyName(
                forMacKeyCode: UInt16(item.code),
                physicalHIDKey: item.physical,
                localLayout: .qwertyUS,
                remoteLayout: .colemak
            ) == item.qwertyToColemak)
        }

        // Non-character and unchanged keys pass through untouched in all 4 combinations.
        let passthrough = ["KeyA", "KeyZ", "Digit1", "Space", "Tab", "Enter", "Escape", "ArrowLeft", "F1", "ShiftLeft", "MetaLeft"]
        let layouts: [OverlookFoundation.KeyboardLayoutKind] = [.qwertyUS, .colemak]
        for local in layouts {
            for remote in layouts {
                for key in passthrough {
                    #expect(KeyboardLayoutMapper.liveHIDKeyName(
                        forMacKeyCode: 0,
                        physicalHIDKey: key,
                        localLayout: local,
                        remoteLayout: remote
                    ) == key)
                }
            }
        }
    }

    @MainActor
    @Test func reservedShortcutLayoutIndependence() {
        let shortcuts = RemoteKeyboardShortcuts()
        let cmdShift: NSEvent.ModifierFlags = [.command, .shift]

        // ⇧⌘R (where keyName == "R" in active layout) must be rejected; ⇧⌘P (keyName == "P") must be allowed.
        for keyCode in UInt16(0)...UInt16(50) {
            let label = RemoteKeyboardShortcut.keyName(for: keyCode)
            let candidate = RemoteKeyboardShortcut(keyCode: keyCode, modifiers: cmdShift)
            let error = shortcuts.validationError(for: candidate, action: .insert)
            if label == "R" {
                #expect(error?.contains("for scanning devices") == true,
                        "Expected keyCode \(keyCode) ('R') to be reserved for scanning devices")
            } else if label == "P" && keyCode != UInt16(kVK_ANSI_M) {
                #expect(error == nil,
                        "Expected ⇧⌘P (keyCode \(keyCode)) not to be falsely reserved, got \(String(describing: error))")
            }
        }

        // On Colemak input sources where physical kVK_ANSI_R has keyName "P", verify ⇧⌘ + kVK_ANSI_R is accepted.
        if RemoteKeyboardShortcut.keyName(for: UInt16(kVK_ANSI_R)) == "P" {
            let colemakP = RemoteKeyboardShortcut(keyCode: UInt16(kVK_ANSI_R), modifiers: cmdShift)
            #expect(shortcuts.validationError(for: colemakP, action: .insert) == nil)
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func inputManagerPasteAndKeySymmetry() async throws {
        let savedLocalLayout = UserDefaults.standard.object(forKey: LocalKeyboardLayout.preferenceKey)
        defer {
            if let savedLocalLayout {
                UserDefaults.standard.set(savedLocalLayout, forKey: LocalKeyboardLayout.preferenceKey)
            } else {
                UserDefaults.standard.removeObject(forKey: LocalKeyboardLayout.preferenceKey)
            }
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SimulatedPasteBoard.self]
        let client = try GLKVMClient(host: "mapping.invalid", allowInsecureTLS: false, configuration: config)
        let device = KVMDevice(
            id: "saved-mapping",
            name: "Mapping Test",
            host: "mapping.invalid",
            port: 443,
            type: .glinetComet,
            authToken: "",
            capabilities: [],
            pasteKeymap: "colemak"
        )

        let input = InputManager()
        input.setGLKVMClient(client)
        input.setKeyboardDevice(device)
        #expect(input.effectiveRemoteLayout == .colemak)

        SimulatedPasteBoard.printRequests = []
        input.startPaste(
            client: client,
            keymap: device.pasteKeymap,
            releases: nil,
            readText: { "Order: 123!\nhello" },
            stillActive: { true }
        )
        while input.isPasteInProgress {
            await Task.yield()
        }
        #expect(input.pasteErrorMessage == nil)
        #expect(SimulatedPasteBoard.printRequests == [
            SimulatedPasteBoard.PrintRequest(query: "keymap=en-us&limit=0", body: ":sgksP 123!\nhkuu;")
        ])

        var matching = device
        matching.pasteKeymap = nil
        input.localKeyboardLayout = .colemakPL
        input.setKeyboardDevice(matching)
        input.setDeviceKeymap("en-us")
        SimulatedPasteBoard.printRequests = []
        input.startPaste(client: client, keymap: nil, releases: nil,
                         readText: { "eŁźo" }, stillActive: { true })
        while input.isPasteInProgress { await Task.yield() }
        #expect(SimulatedPasteBoard.printRequests == [
            .init(query: "keymap=en-us&limit=0", body: "k"),
            .init(query: "keys=AltRight,ShiftLeft,KeyU", body: ""),
            .init(query: "keys=AltRight,KeyX", body: ""),
            .init(query: "keymap=en-us&limit=0", body: ";"),
        ])

        // Live key event symmetry: changing local layout between keyDown and releaseHeldInput / keyUp
        // still releases the exact HID key name sent when the key was pressed.
        if let server = await LocalHIDWebSocketServer() {
            defer { server.stop() }
            let wsClient = try GLKVMClient(host: "127.0.0.1", port: 8080, allowInsecureTLS: false)
            let wsInput = InputManager()
            wsInput.localKeyboardLayout = .colemakPL
            wsInput.setKeyboardDevice(matching)
            wsInput.setGLKVMClient(wsClient)
            await server.waitForConnection()

            wsInput.sendKeyCombination([UInt16(kVK_ANSI_K)], modifiers: [])
            let matched = await server.waitForFrames(count: 2)
            #expect(matched == [.init(key: "KeyK", isDown: true), .init(key: "KeyK", isDown: false)])
            server.clearFrames()
            var different = matching
            different.pasteKeymap = "en-us"
            wsInput.setKeyboardDevice(different)
            wsInput.sendKeyCombination([UInt16(kVK_ANSI_K)], modifiers: [])
            // Immediately flip local layout before the 50ms delayed keyUp fires.
            wsInput.localKeyboardLayout = .qwertyUS
            let frames = await server.waitForFrames(count: 2)
            #expect(frames[0] == LocalHIDWebSocketServer.KeyFrame(key: "KeyE", isDown: true))
            #expect(frames[1] == LocalHIDWebSocketServer.KeyFrame(key: "KeyE", isDown: false))

            // Also verify releaseHeldInput preserves pressed HID key across layout flips.
            server.clearFrames()
            wsInput.localKeyboardLayout = .colemak
            wsInput.sendKeyCombination([UInt16(kVK_ANSI_Semicolon)], modifiers: [])
            wsInput.localKeyboardLayout = .qwertyUS
            await wsInput.releaseHeldInput()?.value
            let releaseFrames = await server.waitForFrames(count: 2)
            #expect(releaseFrames.prefix(2) == [
                LocalHIDWebSocketServer.KeyFrame(key: "KeyO", isDown: true),
                LocalHIDWebSocketServer.KeyFrame(key: "KeyO", isDown: false),
            ])
            wsInput.setGLKVMClient(nil)
        }
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func absoluteMouseClickDiscardsPendingMove() async throws {
        let viewSize = CGSize(width: 1, height: 1)
        let clickPoint = CGPoint(x: 1, y: 0)
        let frames = try await captureMouseClickFrames(absolute: true) { input in
            input.handleVideoMouseMove(pointInView: .zero, viewSize: viewSize, videoSize: nil)
            input.handleVideoMouseButton(button: .left, isDown: true, pointInView: clickPoint, viewSize: viewSize, videoSize: nil)
            input.handleVideoMouseButton(button: .left, isDown: false, pointInView: clickPoint, viewSize: viewSize, videoSize: nil)
        }

        let clickTarget = Data([0x03, 0x7F, 0xFF, 0x80, 0x01]) // (32767, -32767)
        #expect(frames == [clickTarget, leftButtonFrame(isDown: true), clickTarget, leftButtonFrame(isDown: false)])
    }

    @MainActor
    @Test(.timeLimit(.minutes(1)))
    func relativeMouseClickFlushesPendingDeltasBeforeEachButtonTransition() async throws {
        let viewSize = CGSize(width: 1, height: 1)
        let frames = try await captureMouseClickFrames(absolute: false) { input in
            input.handleVideoMouseMove(pointInView: .zero, deltaInView: CGSize(width: 7, height: -3), viewSize: viewSize, videoSize: nil)
            input.handleVideoMouseButton(button: .left, isDown: true, pointInView: .zero, viewSize: viewSize, videoSize: nil)
            input.handleVideoMouseMove(pointInView: .zero, deltaInView: CGSize(width: -4, height: 9), viewSize: viewSize, videoSize: nil)
            input.handleVideoMouseButton(button: .left, isDown: false, pointInView: .zero, viewSize: viewSize, videoSize: nil)
        }

        #expect(frames == [
            Data([0x04, 0x00, 7, 0xFD]), // (7, -3)
            leftButtonFrame(isDown: true),
            Data([0x04, 0x00, 0xFC, 9]), // (-4, 9)
            leftButtonFrame(isDown: false),
        ])
    }

    @MainActor
    private func captureMouseClickFrames(absolute: Bool, send: (InputManager) -> Void) async throws -> [Data] {
        let server = try #require(await LocalHIDWebSocketServer(port: .any))
        defer { server.stop() }
        let port = try #require(server.port)
        let ws = GLKVMClient.WebSocketClient(
            session: URLSession(configuration: .ephemeral),
            request: URLRequest(url: URL(string: "ws://127.0.0.1:\(port)/api/ws")!)
        )
        await ws.connect()

        let input = InputManager()
        // Attach the loopback socket directly so device-config refresh cannot change the mouse mode.
        input.glkvmWebSocketClient = ws
        defer { input.disconnectGLKVMWebSocket() }
        input.setGLKVMAbsoluteMouseMode(absolute)
        input.isMouseCaptureEnabled = true
        send(input)

        // Drain both send paths and mark the end on the wire to catch any late moves.
        await input.mouseMoveSenderTask?.value
        await input.lastHIDTransition?.value
        try await ws.sendHidKey(key: "F24", state: false)
        return await server.waitForFrames(before: Data([0x01, 0x00] + Array("F24".utf8)))
    }

    private func leftButtonFrame(isDown: Bool) -> Data {
        Data([0x02, isDown ? 0x01 : 0x00] + Array("left".utf8))
    }
}
#endif
