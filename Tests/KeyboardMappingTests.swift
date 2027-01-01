import AppKit
import Carbon
import Foundation
import Network

/// Captures `/api/hid/print` and `/api/system/get_config` requests in memory.
private final class SimulatedPasteBoard: URLProtocol {
    struct PrintRequest: Equatable {
        let query: String
        let body: String
    }

    nonisolated(unsafe) static var printRequests: [PrintRequest] = []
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
            Self.printRequests.append(PrintRequest(query: url.query ?? "", body: payload))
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

/// Minimal local WebSocket listener on 127.0.0.1:8080 to capture binary HID key frames.
private final class LocalHIDWebSocketServer: @unchecked Sendable {
    struct KeyFrame: Equatable, Sendable {
        let key: String
        let isDown: Bool
    }

    private let listener: NWListener
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var frames: [KeyFrame] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var connectionWaiters: [CheckedContinuation<Void, Never>] = []

    init?() async {
        let wsOptions = NWProtocolWebSocket.Options()
        wsOptions.autoReplyPing = true
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(wsOptions, at: 0)
        params.allowLocalEndpointReuse = true
        guard let port = NWEndpoint.Port(rawValue: 8080),
              let listener = try? NWListener(using: params, on: port) else {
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
               meta.opcode == .binary,
               data.count >= 2, data[0] == 0x01 {
                let isDown = data[1] == 0x01
                let key = String(decoding: data.dropFirst(2), as: UTF8.self)
                self.record(KeyFrame(key: key, isDown: isDown))
            }
            if error == nil {
                self.receiveNext(on: conn)
            }
        }
    }

    private func record(_ frame: KeyFrame) {
        let toWake: [CheckedContinuation<Void, Never>] = lock.withLock {
            frames.append(frame)
            let w = waiters
            waiters.removeAll()
            return w
        }
        toWake.forEach { $0.resume() }
    }

    func waitForFrames(count: Int) async -> [KeyFrame] {
        while true {
            let current = lock.withLock { frames }
            if current.count >= count { return current }
            await withCheckedContinuation { continuation in
                lock.withLock {
                    if frames.count >= count {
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

@main
struct KeyboardMappingTests {
    @MainActor static func main() async throws {
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            fatalError("Timed out in KeyboardMappingTests")
        }
        defer { timeout.cancel() }
        checkCharacterToHIDMapping()
        checkHIDPrintPayload()
        checkLiveHIDKeyName()
        checkReservedShortcutLayoutIndependence()
        try await checkInputManagerPasteAndKeySymmetry()
        print("Keyboard mapping (Colemak/QWERTY), hidPrint payload, live HID key symmetry and shortcut validation passed.")
    }

    private static func checkCharacterToHIDMapping() {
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
            precondition(KeyboardLayoutMapper.hidStroke(for: lower, layout: .colemak)
                == HIDKeyStroke(key: colemakPhysicalKey, shift: false))
            precondition(KeyboardLayoutMapper.hidStroke(for: upper, layout: .colemak)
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
            precondition(KeyboardLayoutMapper.hidStroke(for: lower, layout: .qwertyUS) == HIDKeyStroke(key: hidKey, shift: false))
            precondition(KeyboardLayoutMapper.hidStroke(for: upper, layout: .qwertyUS) == HIDKeyStroke(key: hidKey, shift: true))
            precondition(KeyboardLayoutMapper.hidStroke(for: lower, layout: .colemak) == HIDKeyStroke(key: hidKey, shift: false))
            precondition(KeyboardLayoutMapper.hidStroke(for: upper, layout: .colemak) == HIDKeyStroke(key: hidKey, shift: true))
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
            precondition(KeyboardLayoutMapper.hidStroke(for: lower, layout: .qwertyUS) == HIDKeyStroke(key: qwertyKey, shift: false))
            precondition(KeyboardLayoutMapper.hidStroke(for: upper, layout: .qwertyUS) == HIDKeyStroke(key: qwertyKey, shift: true))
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
            precondition(KeyboardLayoutMapper.hidStroke(for: char, layout: .qwertyUS) == expected)
            precondition(KeyboardLayoutMapper.hidStroke(for: char, layout: .colemak) == expected)
        }

        // Every printable ASCII scalar + \n + \t maps to a unique HIDKeyStroke in each layout.
        var allChars: [Character] = ["\n", "\t"]
        for scalar in 0x20...0x7E {
            allChars.append(Character(UnicodeScalar(scalar)!))
        }
        precondition(allChars.count == 97)
        let qwertyStrokes = KeyboardLayoutMapper.hidStrokes(for: String(allChars), layout: .qwertyUS)!
        let colemakStrokes = KeyboardLayoutMapper.hidStrokes(for: String(allChars), layout: .colemak)!
        precondition(Set(qwertyStrokes).count == 97)
        precondition(Set(colemakStrokes).count == 97)

        // Unmapped characters and unsupported device keymaps return nil.
        for bad in ["é", "€", "🔒", "\r"] {
            precondition(KeyboardLayoutMapper.hidStrokes(for: bad, layout: .qwertyUS) == nil)
            precondition(KeyboardLayoutMapper.hidStrokes(for: bad, layout: .colemak) == nil)
        }
        precondition(KeyboardLayoutMapper.hidStroke(for: "a", layout: .deviceKeymap("de")) == nil)
        precondition(KeyboardLayoutMapper.hidStrokes(for: "abc", layout: .deviceKeymap("fr")) == nil)
    }

    private static func checkHIDPrintPayload() {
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
            precondition(result.text == entry.expectedText && result.keymap == entry.expectedKeymap,
                         "Expected (\(entry.expectedText), \(String(describing: entry.expectedKeymap))), got \(result)")
        }

        // Round-trip invariant: decoding the emitted en-us characters as QWERTY physical keys
        // equals the Colemak HID strokes of the original printable ASCII string.
        var printable = "\t\n"
        for scalar in 0x20...0x7E { printable.append(Character(UnicodeScalar(scalar)!)) }
        let payload = KeyboardLayoutMapper.hidPrintPayload(for: printable, remoteKeymap: "colemak")
        precondition(payload.keymap == "en-us")
        let emittedAsQWERTY = KeyboardLayoutMapper.hidStrokes(for: payload.text, layout: .qwertyUS)
        let originalAsColemak = KeyboardLayoutMapper.hidStrokes(for: printable, layout: .colemak)
        precondition(emittedAsQWERTY == originalAsColemak)
    }

    private static func checkLiveHIDKeyName() {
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
            precondition(KeyboardLayoutMapper.liveHIDKeyName(
                forMacKeyCode: UInt16(item.code),
                physicalHIDKey: item.physical,
                localLayout: .colemak,
                remoteLayout: .colemak
            ) == item.physical)
        }
        precondition(KeyboardLayoutMapper.liveHIDKeyName(forMacKeyCode: UInt16(kVK_ANSI_S), physicalHIDKey: "KeyS", localLayout: .colemak, remoteLayout: .colemak) == "KeyS")
        precondition(KeyboardLayoutMapper.liveHIDKeyName(forMacKeyCode: UInt16(kVK_ANSI_K), physicalHIDKey: "KeyK", localLayout: .colemak, remoteLayout: .colemak) == "KeyK")
        precondition(KeyboardLayoutMapper.liveHIDKeyName(forMacKeyCode: UInt16(kVK_ANSI_Semicolon), physicalHIDKey: "Semicolon", localLayout: .colemak, remoteLayout: .colemak) == "Semicolon")
        precondition(KeyboardLayoutMapper.liveHIDKeyName(forMacKeyCode: UInt16(kVK_ANSI_P), physicalHIDKey: "KeyP", localLayout: .colemak, remoteLayout: .colemak) == "KeyP")

        // 2. (qwerty, qwerty) -> physical keycodes pass through unchanged.
        for item in crossMappings {
            precondition(KeyboardLayoutMapper.liveHIDKeyName(
                forMacKeyCode: UInt16(item.code),
                physicalHIDKey: item.physical,
                localLayout: .qwertyUS,
                remoteLayout: .qwertyUS
            ) == item.physical)
        }

        // 3. (colemak, qwerty) -> Colemak physical key translated to QWERTY physical key.
        for item in crossMappings {
            precondition(KeyboardLayoutMapper.liveHIDKeyName(
                forMacKeyCode: UInt16(item.code),
                physicalHIDKey: item.physical,
                localLayout: .colemak,
                remoteLayout: .qwertyUS
            ) == item.colemakToQwerty)
        }

        // 4. (qwerty, colemak) -> QWERTY physical key translated to Colemak physical key.
        for item in crossMappings {
            precondition(KeyboardLayoutMapper.liveHIDKeyName(
                forMacKeyCode: UInt16(item.code),
                physicalHIDKey: item.physical,
                localLayout: .qwertyUS,
                remoteLayout: .colemak
            ) == item.qwertyToColemak)
        }

        // Non-character and unchanged keys pass through untouched in all 4 combinations.
        let passthrough = ["KeyA", "KeyZ", "Digit1", "Space", "Tab", "Enter", "Escape", "ArrowLeft", "F1", "ShiftLeft", "MetaLeft"]
        let layouts: [KeyboardLayoutKind] = [.qwertyUS, .colemak]
        for local in layouts {
            for remote in layouts {
                for key in passthrough {
                    precondition(KeyboardLayoutMapper.liveHIDKeyName(
                        forMacKeyCode: 0,
                        physicalHIDKey: key,
                        localLayout: local,
                        remoteLayout: remote
                    ) == key)
                }
            }
        }
    }

    private static func checkReservedShortcutLayoutIndependence() {
        let shortcuts = RemoteKeyboardShortcuts()
        let cmdShift: NSEvent.ModifierFlags = [.command, .shift]

        // ⇧⌘R (where keyName == "R" in active layout) must be rejected; ⇧⌘P (keyName == "P") must be allowed.
        for keyCode in UInt16(0)...UInt16(50) {
            let label = RemoteKeyboardShortcut.keyName(for: keyCode)
            let candidate = RemoteKeyboardShortcut(keyCode: keyCode, modifiers: cmdShift)
            let error = shortcuts.validationError(for: candidate, action: .insert)
            if label == "R" {
                precondition(error?.contains("for scanning devices") == true,
                             "Expected keyCode \(keyCode) ('R') to be reserved for scanning devices")
            } else if label == "P" && keyCode != UInt16(kVK_ANSI_M) {
                precondition(error == nil,
                             "Expected ⇧⌘P (keyCode \(keyCode)) not to be falsely reserved, got \(String(describing: error))")
            }
        }

        // On Colemak input sources where physical kVK_ANSI_R has keyName "P", verify ⇧⌘ + kVK_ANSI_R is accepted.
        if RemoteKeyboardShortcut.keyName(for: UInt16(kVK_ANSI_R)) == "P" {
            let colemakP = RemoteKeyboardShortcut(keyCode: UInt16(kVK_ANSI_R), modifiers: cmdShift)
            precondition(shortcuts.validationError(for: colemakP, action: .insert) == nil)
        }
    }

    @MainActor private static func checkInputManagerPasteAndKeySymmetry() async throws {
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
        precondition(input.effectiveRemoteLayout == .colemak)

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
        precondition(input.pasteErrorMessage == nil)
        precondition(SimulatedPasteBoard.printRequests == [
            SimulatedPasteBoard.PrintRequest(query: "keymap=en-us&limit=0", body: ":sgksP 123!\nhkuu;")
        ])

        // Live key event symmetry: changing local layout between keyDown and releaseHeldInput / keyUp
        // still releases the exact HID key name sent when the key was pressed.
        if let server = await LocalHIDWebSocketServer() {
            defer { server.stop() }
            let wsClient = try GLKVMClient(host: "127.0.0.1", port: 8080, allowInsecureTLS: false)
            let wsInput = InputManager()
            wsInput.localKeyboardLayout = .colemak
            wsInput.setDeviceKeymap("en-us")
            wsInput.setGLKVMClient(wsClient)
            await server.waitForConnection()

            wsInput.sendKeyCombination([UInt16(kVK_ANSI_K)], modifiers: [])
            // Immediately flip local layout before the 50ms delayed keyUp fires.
            wsInput.localKeyboardLayout = .qwertyUS
            let frames = await server.waitForFrames(count: 2)
            precondition(frames[0] == LocalHIDWebSocketServer.KeyFrame(key: "KeyE", isDown: true))
            precondition(frames[1] == LocalHIDWebSocketServer.KeyFrame(key: "KeyE", isDown: false))

            // Also verify releaseHeldInput preserves pressed HID key across layout flips.
            server.clearFrames()
            wsInput.localKeyboardLayout = .colemak
            wsInput.sendKeyCombination([UInt16(kVK_ANSI_Semicolon)], modifiers: [])
            wsInput.localKeyboardLayout = .qwertyUS
            await wsInput.releaseHeldInput()?.value
            let releaseFrames = await server.waitForFrames(count: 2)
            precondition(releaseFrames.prefix(2) == [
                LocalHIDWebSocketServer.KeyFrame(key: "KeyO", isDown: true),
                LocalHIDWebSocketServer.KeyFrame(key: "KeyO", isDown: false),
            ])
            wsInput.setGLKVMClient(nil)
        }
    }
}
