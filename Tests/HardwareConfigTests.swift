import Foundation

/// In-memory HTTP stub for hardware info, HID, MSD, GPIO, and system config endpoints.
private final class SimulatedHardwareBoard: URLProtocol {
    struct RouteKey: Hashable {
        let method: String
        let path: String
    }

    struct StubReply {
        let status: Int
        let body: Data
    }

    nonisolated(unsafe) static var requests: [String] = []
    nonisolated(unsafe) static var replies: [RouteKey: StubReply] = [:]
    nonisolated(unsafe) static var storedConfig = Data("{}".utf8)
    nonisolated(unsafe) static var failConfigReads = false

    static func reset() {
        requests = []
        replies = [:]
        storedConfig = Data("{}".utf8)
        failConfigReads = false
    }

    static func stub(_ method: String, _ path: String, status: Int = 200, json: String) {
        replies[RouteKey(method: method, path: path)] = StubReply(status: status, body: Data(json.utf8))
    }

    static func canonical(_ data: Data) -> String {
        let object = try! JSONSerialization.jsonObject(with: data)
        return String(decoding: try! JSONSerialization.data(withJSONObject: object, options: .sortedKeys), as: UTF8.self)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        precondition(url.host == "hardware.invalid")
        let method = request.httpMethod ?? "GET"
        let full = "\(method) \(url.path)" + (url.query.map { "?" + $0 } ?? "")
        Self.requests.append(full)

        if method == "GET" && url.path == "/api/system/get_config" {
            precondition(request.cachePolicy == .reloadIgnoringLocalCacheData)
            let status = Self.failConfigReads ? 502 : 200
            var body = Data(#"{"ok":true,"result":{"success":true,"config":"#.utf8)
            body.append(Self.storedConfig)
            body.append(Data("}}".utf8))
            send(status: status, data: status == 200 ? body : Data(#"{"ok":false,"result":{}}"#.utf8), url: url)
            return
        }

        if method == "POST" && url.path == "/api/system/set_config" {
            precondition(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            let body = readBody(from: request)
            precondition(try! JSONSerialization.jsonObject(with: body) is [String: Any])
            Self.storedConfig = body
            var responseBody = Data(#"{"ok":true,"result":{"success":true,"config":"#.utf8)
            responseBody.append(Self.storedConfig)
            responseBody.append(Data("}}".utf8))
            send(status: 200, data: responseBody, url: url)
            return
        }

        if let reply = Self.replies[RouteKey(method: method, path: url.path)] {
            if method == "GET" {
                precondition(request.cachePolicy == .reloadIgnoringLocalCacheData)
            }
            send(status: reply.status, data: reply.body, url: url)
            return
        }

        send(status: 404, data: Data(#"{"ok":false,"result":{"error_msg":"Endpoint not found"}}"#.utf8), url: url)
    }

    private func send(status: Int, data: Data, url: URL) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: data)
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

@main
struct HardwareConfigTests {
    @MainActor static func main() async throws {
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [SimulatedHardwareBoard.self]
        let client = try GLKVMClient(host: "hardware.invalid", allowInsecureTLS: false, configuration: session)

        try await checkDeviceInfo(client)
        try await checkHidState(client)
        try await checkHidAndMsdControlEndpoints(client)
        try await checkMsdSummary(client)
        try await checkGpio(client)
        try await checkStoredSystemConfigAndVideoMode(client)
        try await checkResilientOptionalsAnd404s(client)

        print("Hardware info, HID, MSD, GPIO, stored system config, videoMode and 404 resilience passed.")
    }

    private static func expect404(_ block: () async throws -> Void, expectedMessage: String? = nil) async {
        do {
            try await block()
            preconditionFailure("Expected HTTP 404 error")
        } catch GLKVMClient.ClientError.httpError(let statusCode, let body) {
            precondition(statusCode == 404)
            if let expectedMessage {
                precondition(body == expectedMessage)
            }
        } catch {
            preconditionFailure("Expected ClientError.httpError(404), got \(error)")
        }
    }

    private static func checkDeviceInfo(_ client: GLKVMClient) async throws {
        SimulatedHardwareBoard.reset()
        SimulatedHardwareBoard.stub("GET", "/api/info", json: """
        {
          "ok": true,
          "result": {
            "hw": {
              "platform": { "base": "rm1", "model": "GL-RM1", "type": "comet" },
              "health": { "temp": { "cpu": 48.5 } },
              "fan": { "enabled": true, "speed_percent": 62.5, "rpm": 3100, "mode": "auto" }
            },
            "system": {
              "kvmd": { "version": "3.290" },
              "streamer": { "version": "5.47" },
              "kernel": { "release": "6.1.63-gl" },
              "uptime": { "seconds": 12345.5 },
              "host": "comet-lab"
            },
            "meta": {
              "server": { "host": "comet-meta.local" }
            }
          }
        }
        """)

        let nested = try await client.getDeviceInfo(fields: ["hw", "system"])
        precondition(SimulatedHardwareBoard.requests == ["GET /api/info?fields=hw,system"])
        precondition(nested.platform == "rm1")
        precondition(nested.model == "GL-RM1")
        precondition(nested.hardwareType == "comet")
        precondition(nested.socTemperatureC == 48.5)
        precondition(nested.fan == GLKVMDeviceInfo.Fan(enabled: true, speedPercent: 62.5, rpm: 3100, status: "auto"))
        precondition(nested.kvmdVersion == "3.290")
        precondition(nested.streamerVersion == "5.47")
        precondition(nested.kernel == "6.1.63-gl")
        precondition(nested.uptimeSeconds == 12345.5)
        precondition(nested.host == "comet-meta.local")

        // Flat / alternate firmware field variants.
        SimulatedHardwareBoard.requests = []
        SimulatedHardwareBoard.stub("GET", "/api/info", json: """
        {
          "ok": true,
          "result": {
            "platform": "rm10",
            "hardware_type": "kvm",
            "soc_temp": "51.25",
            "fan_enabled": false,
            "fan_speed": 0,
            "fan_rpm": 0,
            "fan_status": "idle",
            "kvmd_version": "4.0",
            "streamer_version": "6.1",
            "kernel": "6.6.1",
            "uptime_seconds": 99,
            "host": "kvm-flat"
          }
        }
        """)
        let flat = try await client.getDeviceInfo()
        precondition(SimulatedHardwareBoard.requests == ["GET /api/info"])
        precondition(flat.platform == "rm10")
        precondition(flat.model == nil)
        precondition(flat.hardwareType == "kvm")
        precondition(flat.socTemperatureC == 51.25)
        precondition(flat.fan == GLKVMDeviceInfo.Fan(enabled: false, speedPercent: 0, rpm: 0, status: "idle"))
        precondition(flat.kvmdVersion == "4.0")
        precondition(flat.streamerVersion == "6.1")
        precondition(flat.kernel == "6.6.1")
        precondition(flat.uptimeSeconds == 99)
        precondition(flat.host == "kvm-flat")
    }

    private static func checkHidState(_ client: GLKVMClient) async throws {
        SimulatedHardwareBoard.reset()
        SimulatedHardwareBoard.stub("GET", "/api/hid", json: """
        {
          "ok": true,
          "result": {
            "enabled": true,
            "online": true,
            "busy": false,
            "connected": true,
            "keyboard": {
              "online": true,
              "leds": { "caps": true, "scroll": false, "num": true },
              "outputs": { "active": "usb", "available": ["usb", "  ", "ps2"] }
            },
            "mouse": {
              "online": true,
              "absolute": false,
              "outputs": { "active": "usb-rel", "available": ["usb", "usb-rel"] }
            },
            "jiggler": {
              "enabled": true,
              "active": true,
              "interval": 60
            }
          }
        }
        """)

        let hid = try await client.getHidHardwareState()
        precondition(SimulatedHardwareBoard.requests == ["GET /api/hid"])
        precondition(hid.enabled && hid.online && !hid.busy && hid.connected == true)
        precondition(hid.keyboard.online)
        precondition(hid.keyboard.leds == GLKVMHidState.KeyboardLEDs(caps: true, scroll: false, num: true))
        precondition(hid.keyboard.outputs == GLKVMHidState.Outputs(active: "usb", available: ["usb", "ps2"]))
        precondition(hid.mouse.online && !hid.mouse.absolute)
        precondition(hid.mouse.outputs == GLKVMHidState.Outputs(active: "usb-rel", available: ["usb", "usb-rel"]))
        precondition(hid.jiggler == GLKVMHidState.Jiggler(enabled: true, active: true, interval: 60))
    }

    private static func checkHidAndMsdControlEndpoints(_ client: GLKVMClient) async throws {
        SimulatedHardwareBoard.reset()
        SimulatedHardwareBoard.stub("POST", "/api/hid/set_params", json: #"{"ok":true,"result":{}}"#)
        SimulatedHardwareBoard.stub("POST", "/api/hid/set_connected", json: #"{"ok":true,"result":{}}"#)
        SimulatedHardwareBoard.stub("POST", "/api/msd/reset", json: #"{"ok":true,"result":{}}"#)

        try await client.setHIDParams(["mouse_polling": "20", "relative_sense": "5"])
        try await client.setHidConnected(true)
        try await client.setHidConnected(false)
        try await client.msdReset()

        precondition(SimulatedHardwareBoard.requests.count == 4)
        let setParamsURL = URLComponents(string: "http://hardware.invalid" + SimulatedHardwareBoard.requests[0].dropFirst("POST ".count))!
        precondition(setParamsURL.path == "/api/hid/set_params")
        let queryDict = Dictionary(uniqueKeysWithValues: (setParamsURL.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        precondition(queryDict == ["mouse_polling": "20", "relative_sense": "5"])
        precondition(SimulatedHardwareBoard.requests[1] == "POST /api/hid/set_connected?connected=true")
        precondition(SimulatedHardwareBoard.requests[2] == "POST /api/hid/set_connected?connected=false")
        precondition(SimulatedHardwareBoard.requests[3] == "POST /api/msd/reset")

        // Verify HTTP error propagation on these endpoints.
        SimulatedHardwareBoard.stub("POST", "/api/hid/set_params", status: 400, json: #"{"ok":false,"result":{"error_msg":"Bad HID param"}}"#)
        SimulatedHardwareBoard.stub("POST", "/api/hid/set_connected", status: 409, json: #"{"ok":false,"result":{"error_msg":"HID busy"}}"#)
        SimulatedHardwareBoard.stub("POST", "/api/msd/reset", status: 500, json: #"{"ok":false,"result":{"error_msg":"MSD reset failed"}}"#)

        for (op, expectedCode, expectedMsg): (() async throws -> Void, Int, String) in [
            ({ try await client.setHIDParams(["mouse_polling": "999"]) }, 400, "Bad HID param"),
            ({ try await client.setHidConnected(true) }, 409, "HID busy"),
            ({ try await client.msdReset() }, 500, "MSD reset failed"),
        ] {
            do {
                try await op()
                preconditionFailure("Expected HTTP \(expectedCode)")
            } catch GLKVMClient.ClientError.httpError(let statusCode, let body) {
                precondition(statusCode == expectedCode && body == expectedMsg)
            }
        }
    }

    private static func checkMsdSummary(_ client: GLKVMClient) async throws {
        SimulatedHardwareBoard.reset()
        SimulatedHardwareBoard.stub("GET", "/api/msd", json: """
        {
          "ok": true,
          "result": {
            "online": true,
            "busy": false,
            "drive": {
              "connected": true,
              "cdrom": true,
              "rw": false,
              "image": { "name": "ubuntu-24.04.iso" }
            },
            "storage": {
              "parts": {
                "1": { "size": 32000000000, "free": 18500000000 }
              }
            }
          }
        }
        """)

        let summary = try await client.getMsdHardwareSummary()
        precondition(SimulatedHardwareBoard.requests == ["GET /api/msd"])
        precondition(summary.online && summary.enabled && !summary.busy)
        precondition(summary.connected == true)
        precondition(summary.cdrom == true && summary.rw == false)
        precondition(summary.image == "ubuntu-24.04.iso")
        precondition(summary.storageSize == 32_000_000_000)
        precondition(summary.storageFree == 18_500_000_000)

        // Direct fields and disconnected drive partition.
        SimulatedHardwareBoard.stub("GET", "/api/msd", json: """
        {
          "ok": true,
          "result": {
            "enabled": false,
            "online": true,
            "busy": true,
            "drive_partition": { "connected": false },
            "cdrom": false,
            "rw": true,
            "image": "boot.img",
            "storage_size": "4096",
            "storage_free": 1024
          }
        }
        """)
        let direct = try await client.getMsdHardwareSummary()
        precondition(!direct.enabled && direct.online && direct.busy)
        precondition(direct.connected == false)
        precondition(direct.cdrom == false && direct.rw == true)
        precondition(direct.image == "boot.img")
        precondition(direct.storageSize == 4096 && direct.storageFree == 1024)
    }

    private static func checkGpio(_ client: GLKVMClient) async throws {
        SimulatedHardwareBoard.reset()
        SimulatedHardwareBoard.stub("GET", "/api/gpio", json: """
        {
          "ok": true,
          "result": {
            "model": {
              "scheme": {
                "inputs": {
                  "led_pwr": { "name": "Power LED" }
                },
                "outputs": {
                  "relay1": { "name": "ATX Relay", "switch": true, "pulse": { "delay": 0.5 } },
                  "btn_reset": { "name": "Reset Button", "switch": false, "pulse": true, "delay": 0.2 }
                }
              }
            },
            "state": {
              "inputs": {
                "led_pwr": { "state": true, "online": true }
              },
              "outputs": {
                "relay1": { "state": false, "online": true, "busy": false },
                "btn_reset": { "state": false, "online": true, "busy": true }
              }
            }
          }
        }
        """)

        let gpio = try await client.getGpioState()
        precondition(SimulatedHardwareBoard.requests == ["GET /api/gpio"])
        precondition(gpio.inputs == [
            GLKVMGpioChannel(
                channel: "led_pwr",
                name: "Power LED",
                state: true,
                online: true,
                busy: false,
                supportsSwitch: false,
                supportsPulse: false,
                pulseDelay: nil
            )
        ])
        precondition(gpio.outputs == [
            GLKVMGpioChannel(
                channel: "btn_reset",
                name: "Reset Button",
                state: false,
                online: true,
                busy: true,
                supportsSwitch: false,
                supportsPulse: true,
                pulseDelay: 0.2
            ),
            GLKVMGpioChannel(
                channel: "relay1",
                name: "ATX Relay",
                state: false,
                online: true,
                busy: false,
                supportsSwitch: true,
                supportsPulse: true,
                pulseDelay: 0.5
            ),
        ])

        SimulatedHardwareBoard.stub("POST", "/api/gpio/switch", json: #"{"ok":true,"result":{}}"#)
        SimulatedHardwareBoard.stub("POST", "/api/gpio/pulse", json: #"{"ok":true,"result":{}}"#)
        SimulatedHardwareBoard.requests = []
        try await client.setGpioSwitch(channel: "relay1", state: true)
        try await client.setGpioSwitch(channel: "relay1", state: false)
        try await client.pulseGpio(channel: "btn_reset")
        try await client.pulseGpio(channel: "relay1", delay: 0.75)
        precondition(SimulatedHardwareBoard.requests == [
            "POST /api/gpio/switch?channel=relay1&state=true",
            "POST /api/gpio/switch?channel=relay1&state=false",
            "POST /api/gpio/pulse?channel=btn_reset",
            "POST /api/gpio/pulse?channel=relay1&delay=0.75",
        ])

        // Array-encoded channels decode cleanly too.
        SimulatedHardwareBoard.stub("GET", "/api/gpio", json: """
        {
          "ok": true,
          "result": {
            "inputs": [{ "id": "in0", "name": "Sense", "state": false }],
            "outputs": [{ "channel": "out0", "switch": true, "pulse": true, "delay": 1.0, "state": true }]
          }
        }
        """)
        let arrayGpio = try await client.getGpioState()
        precondition(arrayGpio.inputs.count == 1 && arrayGpio.inputs[0].channel == "in0" && arrayGpio.inputs[0].state == false)
        precondition(arrayGpio.outputs.count == 1 && arrayGpio.outputs[0].channel == "out0" && arrayGpio.outputs[0].supportsSwitch && arrayGpio.outputs[0].supportsPulse)

        // Numeric and string boolean GPIO coercion (0/1 and "true"/"false").
        SimulatedHardwareBoard.stub("GET", "/api/gpio", json: """
        {
          "ok": true,
          "result": {
            "inputs": {
              "in_on": { "name": "In On", "online": 1, "state": 1 },
              "in_off": { "name": "In Off", "online": 0, "state": 0 }
            },
            "outputs": {
              "out_num": { "name": "Out Num", "switch": 1, "pulse": 1, "online": "true", "busy": 0, "state": 0 },
              "out_str": { "name": "Out Str", "switch": "0", "pulse": { "enabled": 0, "delay": 0.3 }, "online": "false", "busy": "1", "state": "true" }
            }
          }
        }
        """)
        let coerced = try await client.getGpioState()
        precondition(coerced.inputs == [
            GLKVMGpioChannel(
                channel: "in_off",
                name: "In Off",
                state: false,
                online: false,
                busy: false,
                supportsSwitch: false,
                supportsPulse: false,
                pulseDelay: nil
            ),
            GLKVMGpioChannel(
                channel: "in_on",
                name: "In On",
                state: true,
                online: true,
                busy: false,
                supportsSwitch: false,
                supportsPulse: false,
                pulseDelay: nil
            ),
        ])
        precondition(coerced.outputs == [
            GLKVMGpioChannel(
                channel: "out_num",
                name: "Out Num",
                state: false,
                online: true,
                busy: false,
                supportsSwitch: true,
                supportsPulse: true,
                pulseDelay: nil
            ),
            GLKVMGpioChannel(
                channel: "out_str",
                name: "Out Str",
                state: true,
                online: false,
                busy: true,
                supportsSwitch: false,
                supportsPulse: false,
                pulseDelay: 0.3
            ),
        ])
    }

    private static func checkStoredSystemConfigAndVideoMode(_ client: GLKVMClient) async throws {
        SimulatedHardwareBoard.reset()
        SimulatedHardwareBoard.storedConfig = Data(#"{"language":"en","port_names":{"1":"Rack"},"stream_quality":2,"video_mode":"H264"}"#.utf8)

        let raw = try await client.getStoredSystemConfig()
        precondition(SimulatedHardwareBoard.requests == ["GET /api/system/get_config"])
        precondition(raw["language"] == .string("en"))
        precondition(raw["video_mode"] == .string("H264"))
        precondition(raw["port_names"] == .object(["1": .string("Rack")]))

        // Empty changes read without writing.
        SimulatedHardwareBoard.requests = []
        let untouched = try await client.setStoredSystemConfigValues([:])
        precondition(untouched == raw)
        precondition(SimulatedHardwareBoard.requests == ["GET /api/system/get_config"])

        // Partial stored update preserves console-only keys and updates video_mode.
        SimulatedHardwareBoard.requests = []
        let updated = try await client.setStoredSystemConfigValues([
            "video_mode": .string("MJPEG"),
            "edid": .string("custom-edid"),
        ])
        precondition(SimulatedHardwareBoard.requests == ["GET /api/system/get_config", "POST /api/system/set_config"])
        precondition(SimulatedHardwareBoard.canonical(SimulatedHardwareBoard.storedConfig) ==
            #"{"edid":"custom-edid","language":"en","port_names":{"1":"Rack"},"stream_quality":2,"video_mode":"MJPEG"}"#)
        precondition(updated["video_mode"] == .string("MJPEG"))
        precondition(updated["language"] == .string("en"))

        // Round-trip through typed GLKVMSystemConfig.videoMode.
        let typed = try await client.getSystemConfig()
        precondition(typed.videoMode == "MJPEG")
        var switched = typed
        switched.videoMode = "H264"
        let afterSwitch = try await client.setSystemConfig(switched, changedFrom: typed)
        precondition(afterSwitch.videoMode == "H264")
        let roundTripped = try await client.getSystemConfig()
        precondition(roundTripped.videoMode == "H264")
        precondition(SimulatedHardwareBoard.canonical(SimulatedHardwareBoard.storedConfig) ==
            #"{"edid":"custom-edid","language":"en","port_names":{"1":"Rack"},"stream_quality":2,"video_mode":"H264"}"#)

        // Read failure aborts stored writes before POST.
        SimulatedHardwareBoard.failConfigReads = true
        SimulatedHardwareBoard.requests = []
        let snapshot = SimulatedHardwareBoard.storedConfig
        do {
            _ = try await client.setStoredSystemConfigValues(["video_mode": .string("MJPEG")])
            preconditionFailure("Expected read failure to abort write")
        } catch GLKVMClient.ClientError.httpError(statusCode: 502, body: _) {}
        precondition(SimulatedHardwareBoard.requests == ["GET /api/system/get_config"])
        precondition(SimulatedHardwareBoard.storedConfig == snapshot)
    }

    private static func checkResilientOptionalsAnd404s(_ client: GLKVMClient) async throws {
        SimulatedHardwareBoard.reset()
        // Empty objects decode safely for all hardware models.
        SimulatedHardwareBoard.stub("GET", "/api/info", json: #"{"ok":true,"result":{"hw":{"fan":{}},"host":"   "}}"#)
        SimulatedHardwareBoard.stub("GET", "/api/hid", json: #"{"ok":true,"result":{}}"#)
        SimulatedHardwareBoard.stub("GET", "/api/msd", json: #"{"ok":true,"result":{}}"#)
        SimulatedHardwareBoard.stub("GET", "/api/gpio", json: #"{"ok":true,"result":{}}"#)

        let emptyInfo = try await client.getDeviceInfo()
        precondition(emptyInfo.platform == nil && emptyInfo.model == nil && emptyInfo.fan == nil && emptyInfo.host == nil)
        let emptyHid = try await client.getHidHardwareState()
        precondition(!emptyHid.enabled && !emptyHid.online && emptyHid.connected == nil && emptyHid.keyboard.outputs.available.isEmpty)
        let emptyMsd = try await client.getMsdHardwareSummary()
        precondition(!emptyMsd.enabled && !emptyMsd.online && emptyMsd.connected == nil && emptyMsd.image == nil && emptyMsd.storageSize == nil)
        let emptyGpio = try await client.getGpioState()
        precondition(emptyGpio.inputs.isEmpty && emptyGpio.outputs.isEmpty)

        // Missing endpoints (404) report ClientError.httpError(404) cleanly.
        SimulatedHardwareBoard.replies.removeAll()
        await expect404({ _ = try await client.getDeviceInfo() }, expectedMessage: "Endpoint not found")
        await expect404({ _ = try await client.getHidHardwareState() }, expectedMessage: "Endpoint not found")
        await expect404({ _ = try await client.getMsdHardwareSummary() }, expectedMessage: "Endpoint not found")
        await expect404({ _ = try await client.getGpioState() }, expectedMessage: "Endpoint not found")
        await expect404({ try await client.setGpioSwitch(channel: "relay1", state: true) }, expectedMessage: "Endpoint not found")
        await expect404({ try await client.pulseGpio(channel: "relay1") }, expectedMessage: "Endpoint not found")

        // Verify /api/system/get_config 404 propagates through getStoredSystemConfig.
        let raw404ConfigSession = URLSessionConfiguration.ephemeral
        raw404ConfigSession.protocolClasses = [MissingConfigProtocol.self]
        let missingClient = try GLKVMClient(host: "missing.invalid", allowInsecureTLS: false, configuration: raw404ConfigSession)
        await expect404({ _ = try await missingClient.getStoredSystemConfig() }, expectedMessage: "Not supported")
    }
}

private final class MissingConfigProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let url = request.url!
        precondition(url.host == "missing.invalid")
        let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: Data(#"{"ok":false,"result":{"message":"Not supported"}}"#.utf8))
        client!.urlProtocolDidFinishLoading(self)
    }
}
