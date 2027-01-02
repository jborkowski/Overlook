import Foundation
import Testing
import OverlookDevice
import OverlookInput
@testable import OverlookStreaming
#if canImport(WebRTC)
#if os(macOS)
import AppKit
#endif
import Synchronization
import WebRTC
#endif

/// Hold real URLSession requests in memory until the test releases or cancels them.
private final class DelayedKVM: URLProtocol, @unchecked Sendable {
    static let requests = AsyncStream.makeStream(of: DelayedKVM.self)
    private let stopped = AsyncStream.makeStream(of: Void.self)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        precondition(request.url?.host == "session.invalid")
        Self.requests.continuation.yield(self)
    }

    override func stopLoading() {
        stopped.continuation.yield(())
        stopped.continuation.finish()
    }

    /// URLSession can call stopLoading on successful requests too. Wait only
    /// on the specific outstanding request to which we have never replied.
    @MainActor
    func waitUntilStopped() async {
        var signals = stopped.stream.makeAsyncIterator()
        let signal: Void? = await signals.next()
        #expect(signal != nil)
    }

    func reply() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: Data(#"{"ok":true,"result":{}}"#.utf8))
        client!.urlProtocolDidFinishLoading(self)
    }
}

@Suite(.serialized)
struct SessionSafetyTests {
    @Test(.timeLimit(.minutes(1)))
    @MainActor
    func sessionHandoffPasteAndRemoteLoginSafety() async throws {
        let suite = "Overlook.SessionSafety.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let manager = KVMDeviceManager(deviceDefaults: defaults, credentials: TestCredentials())
        let device = manager.saveManualDevice(host: "session.invalid", port: 443)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DelayedKVM.self]
        let client = try GLKVMClient(host: device.host, allowInsecureTLS: false, configuration: config)
        let replacement = try GLKVMClient(host: device.host, allowInsecureTLS: false, configuration: config)
        var requests = DelayedKVM.requests.stream.makeAsyncIterator()

        // The window and menu bar share this handoff from HID to WebRTC.
        enum Completion: CaseIterable { case disconnect, replaceClient, replaceDevice, replaceAttempt, connected }
        for scenario in Completion.allCases {
            let attempt = try #require(manager.beginConnectionAttempt())
            manager.connectedDevice = device
            manager.glkvmClient = client
            var starts = 0
            let connection = Task { @MainActor in
                defer { manager.endConnectionAttempt(attempt) }
                try await manager.finishConnection(to: device, attempt: attempt, prepareInput: {
                    #expect($0 === client)
                }) { starts += 1 }
            }
            let hid = try #require(await requests.next())
            #expect(hid.request.url?.path == "/api/hid/set_connected")
            #expect(hid.request.url?.query == "connected=true")
            switch scenario {
            case .disconnect: manager.disconnectFromDevice()
            case .replaceClient: manager.glkvmClient = replacement
            case .replaceDevice: manager.connectedDevice = manager.saveManualDevice(host: device.host, port: 8443)
            case .replaceAttempt:
                manager.disconnectFromDevice()
                #expect(manager.beginConnectionAttempt() != nil)
                manager.connectedDevice = device
                manager.glkvmClient = client
            case .connected: break
            }
            hid.reply()
            try await connection.value
            #expect(starts == (scenario == .connected ? 1 : 0))
            #expect(manager.isStartingConnection == (scenario == .replaceAttempt))
            manager.disconnectFromDevice()
        }

        // Exercise the HTTP request itself, without the system clipboard or an event tap.
        let input = InputManager()
        // Cancellation before clipboard access must also prevent the read itself.
        input.startPaste(
            client: client,
            keymap: "en-us",
            releases: nil,
            readText: {
                Issue.record("Read after cancel")
                return ""
            },
            stillActive: { true }
        )
        input.cancelPaste()
        func paste(_ length: Int) {
            input.startPaste(
                client: client,
                keymap: "en-us",
                releases: nil,
                readText: { String(repeating: "x", count: length) },
                stillActive: { true }
            )
        }
        paste(1100)
        let first = try #require(await requests.next())
        #expect(first.request.url?.path == "/api/hid/print")
        #expect(input.pasteProgress == .init(typedCharacters: 0, totalCharacters: 1100))
        first.reply()
        let second = try #require(await requests.next())
        #expect(input.pasteProgress == .init(typedCharacters: 500, totalCharacters: 1100))
        input.cancelPaste()
        #expect(!input.isPasteInProgress && input.pasteProgress == nil)
        paste(75) // An old cancellation must not clear the new task.
        await second.waitUntilStopped()
        let next = try #require(await requests.next())
        #expect(input.pasteProgress == .init(typedCharacters: 0, totalCharacters: 75))
        input.setViewOnly(true)
        await next.waitUntilStopped()
        paste(30)
        #expect(!input.isPasteInProgress && input.pasteProgress == nil && input.pasteErrorMessage == nil)
        input.setViewOnly(false)
        paste(501)
        let beforeReconnect = try #require(await requests.next())
        input.releaseHeldInput(preservingPaste: true)
        beforeReconnect.reply()
        let afterReconnect = try #require(await requests.next())
        #expect(input.pasteProgress == .init(typedCharacters: 500, totalCharacters: 501))
        afterReconnect.reply()
        while input.isPasteInProgress { await Task.yield() }
        #expect(input.pasteProgress == nil && input.pasteErrorMessage == nil)

        // Remote login password typing cancels cleanly on view-only and client replacement,
        // and device pasteKeymap = "colemak" maps /api/hid/print to keymap=en-us.
        var colemakDevice = device
        colemakDevice.pasteKeymap = "colemak"
        input.setTransportMode(.webRTC)
        input.setGLKVMClient(client)
        input.setKeyboardDevice(colemakDevice)

        input.typeRemoteLoginPassword(for: colemakDevice, password: "ab", pressReturn: true, client: client, stillActive: { true })
        var loginKey1: DelayedKVM?
        while let req = await requests.next() {
            let path = req.request.url?.path
            if path == "/api/system/get_config" || path == "/api/ws" {
                req.reply()
                continue
            }
            loginKey1 = req
            break
        }
        let firstLoginKey = try #require(loginKey1)
        #expect(firstLoginKey.request.url?.path == "/api/hid/events/send_key")
        #expect(firstLoginKey.request.url?.query == "key=KeyA&state=true")
        input.setViewOnly(true)
        await firstLoginKey.waitUntilStopped()
        // Cleanup releases the pressed key while the session is still connected.
        var cleanupKey1: DelayedKVM?
        while let req = await requests.next() {
            let path = req.request.url?.path
            if path == "/api/system/get_config" || path == "/api/ws" {
                req.reply()
                continue
            }
            cleanupKey1 = req
            break
        }
        let firstCleanupKey = try #require(cleanupKey1)
        #expect(firstCleanupKey.request.url?.path == "/api/hid/events/send_key")
        #expect(firstCleanupKey.request.url?.query == "key=KeyA&state=false")
        firstCleanupKey.reply()
        #expect(!input.isPasteInProgress && input.pasteProgress == nil && input.pasteErrorMessage == nil)
        input.typeRemoteLoginPassword(for: colemakDevice, password: "ab", pressReturn: false, client: client, stillActive: { true })
        #expect(!input.isPasteInProgress)
        input.setViewOnly(false)

        input.typeRemoteLoginPassword(for: colemakDevice, password: "ab", pressReturn: false, client: client, stillActive: { true })
        var loginKey2: DelayedKVM?
        while let req = await requests.next() {
            let path = req.request.url?.path
            if path == "/api/system/get_config" || path == "/api/ws" {
                req.reply()
                continue
            }
            loginKey2 = req
            break
        }
        let secondLoginKey = try #require(loginKey2)
        #expect(secondLoginKey.request.url?.path == "/api/hid/events/send_key")
        input.setGLKVMClient(replacement)
        await secondLoginKey.waitUntilStopped()
        #expect(!input.isPasteInProgress && input.pasteProgress == nil && input.pasteErrorMessage == nil)

        input.startPaste(
            client: replacement,
            keymap: colemakDevice.pasteKeymap,
            releases: nil,
            readText: { "hello" },
            stillActive: { true }
        )
        var colemakPrint: DelayedKVM?
        while let req = await requests.next() {
            let path = req.request.url?.path
            if path == "/api/system/get_config" || path == "/api/ws" {
                req.reply()
                continue
            }
            colemakPrint = req
            break
        }
        let printReq = try #require(colemakPrint)
        #expect(printReq.request.url?.path == "/api/hid/print")
        #expect(printReq.request.url?.query == "keymap=en-us&limit=0")
        printReq.reply()
        while input.isPasteInProgress { await Task.yield() }
        #expect(input.pasteProgress == nil && input.pasteErrorMessage == nil)
    }

#if canImport(WebRTC)
    #if os(macOS)
    private final class VideoProbe: NSView, RTCVideoRenderer {
        nonisolated let frames = Mutex(0)
        nonisolated let size = Mutex<CGSize?>(nil)
        nonisolated func renderFrame(_ frame: RTCVideoFrame?) {
            if frame != nil { frames.withLock { $0 += 1 } }
        }
        nonisolated func setSize(_ size: CGSize) {
            self.size.withLock { $0 = size }
        }
    }

    @Test
    @MainActor
    func videoSizeFollowsRenderedFramesWithoutSetSize() async throws {
        RTCInitializeSSL()
        let factory = RTCPeerConnectionFactory()
        let track = factory.videoTrack(with: factory.videoSource(), trackId: "size-test")
        let rtc = WebRTCManager()
        let view = VideoProbe()
        rtc.videoView = view
        rtc.setVideoTrack(track)
        defer { rtc.disconnect() }

        var pixels: CVPixelBuffer?
        try #require(CVPixelBufferCreate(nil, 128, 96, kCVPixelFormatType_32BGRA, nil, &pixels) == kCVReturnSuccess)
        let buffer = RTCCVPixelBuffer(
            pixelBuffer: try #require(pixels), adaptedWidth: 40, adaptedHeight: 20,
            cropWidth: 80, cropHeight: 48, cropX: 16, cropY: 16
        )
        func render(_ rotation: RTCVideoRotation) {
            rtc.renderFrame(RTCVideoFrame(buffer: buffer, rotation: rotation, timeStampNs: 0))
        }
        func flushMainQueue() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        #expect(rtc.videoSize == nil)
        render(._90) // Call the renderer directly so WebRTC cannot send a size hint.
        await flushMainQueue()
        let portrait = CGSize(width: 48, height: 80)
        let landscape = CGSize(width: 80, height: 48)
        #expect(view.frames.withLock { $0 } == 1)
        #expect(view.size.withLock { $0 } == nil)
        #expect(rtc.videoSize == portrait)

        render(._180)
        await flushMainQueue()
        #expect(rtc.videoSize == landscape)

        render(._270)
        rtc.setVideoRenderingPaused(true)
        rtc.setVideoRenderingPaused(false)
        await flushMainQueue()
        #expect(rtc.videoSize == landscape) // The queued portrait size was from the previous attachment.

        let hint = CGSize(width: 40, height: 20)
        rtc.setSize(hint)
        await flushMainQueue()
        #expect(view.size.withLock { $0 } == hint)
        #expect(rtc.videoSize == hint) // The size hint still works before the first frame after reattachment.

        render(._270) // Same dimensions as the discarded frame, now on the new attachment.
        rtc.setSize(hint)
        await flushMainQueue()
        #expect(rtc.videoSize == portrait) // A hint cannot overwrite the dimensions Metal displays.

        render(._0)
        rtc.isStreamPausedForBackground = true
        await flushMainQueue()
        #expect(rtc.videoSize == portrait)
        rtc.isStreamPausedForBackground = false

        render(._90)
        render(._0)
        rtc.disconnect()
        await flushMainQueue()
        #expect(rtc.videoSize == nil)
    }

    @Test
    @MainActor
    func videoRenderingPauseResumeOCRAndDisconnect() {
        RTCInitializeSSL()
        let factory = RTCPeerConnectionFactory()
        let source = factory.videoSource()
        let capturer = RTCVideoCapturer(delegate: source)
        let track = factory.videoTrack(with: source, trackId: "test")
        let rtc = WebRTCManager()
        let view = VideoProbe()
        rtc.videoView = view
        rtc.setVideoTrack(track)
        rtc.setFrameCaptureEnabled(true)
        var buffer: CVPixelBuffer?
        #expect(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
        func send(_ index: Int64, expectedCount: Int) {
            let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: buffer!), rotation: ._0, timeStampNs: index * 100_000_000)
            source.capturer(capturer, didCapture: frame)
            #expect(view.frames.withLock { $0 } == expectedCount)
        }
        send(1, expectedCount: 1)
        #expect(rtc.currentFrame != nil)
        rtc.setVideoRenderingPaused(true)
        send(2, expectedCount: 1)
        rtc.setVideoRenderingPaused(false)
        send(3, expectedCount: 2)
        rtc.disconnect()
        #expect(rtc.currentFrame == nil)

        let headless = WebRTCManager()
        headless.setVideoTrack(track)
        headless.setFrameCaptureEnabled(true)
        send(4, expectedCount: 2)
        #expect(headless.currentFrame != nil)
        headless.disconnect()
    }

    @Test
    @MainActor
    func hasReceivedVideoFrameLifecycle() async {
        RTCInitializeSSL()
        let factory = RTCPeerConnectionFactory()
        let track = factory.videoTrack(with: factory.videoSource(), trackId: "first-frame-test")
        let rtc = WebRTCManager()
        let view = VideoProbe()
        rtc.videoView = view
        rtc.setVideoTrack(track)
        defer { rtc.disconnect() }

        #expect(!rtc.hasReceivedVideoFrame)
        rtc.isStreamStalled = true
        rtc.lastDisconnectReason = "Video stream stalled"

        var buffer: CVPixelBuffer?
        #expect(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
        rtc.renderFrame(RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: buffer!), rotation: ._0, timeStampNs: 0))
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        #expect(rtc.hasReceivedVideoFrame)
        #expect(!rtc.isStreamStalled)
        #expect(rtc.lastDisconnectReason == nil)

        rtc.disconnect()
        #expect(!rtc.hasReceivedVideoFrame)
    }
    #endif

    /// Use the real connection path but stop before opening a signaling socket.
    @Test
    @MainActor
    func microphonePreferencePreservedAcrossConnect() async throws {
        let suite = "Overlook.SessionSafety.Mic.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let device = KVMDevice(
            id: "saved-fixture",
            name: "Fixture",
            host: "[",
            port: 443,
            type: .glinetComet,
            authToken: "",
            capabilities: []
        )
        #expect(URL(string: device.webRTCURL) == nil)
        RTCInitializeSSL()
        let rtc = WebRTCManager(audioDefaults: defaults, requestMicrophoneAccess: {
            Issue.record("Unexpected microphone request")
            return false
        })
        for withSelection in [true, false] {
            rtc.disconnect(endingSession: true)
            await rtc.setAudio(microphone: true, enabled: true)
            #expect(rtc.audioPreferences(for: nil).microphone)
            if withSelection { rtc.selectAudioDevice(device) }
            #expect(rtc.audioPreferences(for: device).microphone)
            await rtc.setAudio(microphone: true, enabled: false, for: device)
            #expect(!rtc.audioPreferences(for: device).microphone)
            let before = ConnectionAudioPreferences.load(for: device, from: defaults)
            #expect(!before.microphone)
            do {
                try await rtc.connect(to: device)
                Issue.record("Invalid fixture URL unexpectedly connected")
            } catch WebRTCError.invalidSignalingURL { }
            let saved = ConnectionAudioPreferences.load(for: device, from: defaults)
            #expect(!rtc.micEnabled && !rtc.audioPreferences(for: device).microphone && before == saved)
        }
    }
#endif
}
