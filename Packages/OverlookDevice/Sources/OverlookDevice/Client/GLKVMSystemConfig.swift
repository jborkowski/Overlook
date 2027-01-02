import Foundation
import OverlookFoundation

public struct GLKVMSystemGetConfigResult: Decodable, Sendable {
    public let config: GLKVMSystemConfig
}

/// The settings object exactly as the device stores it, with the keys Overlook has no field for.
public struct GLKVMSystemStoredConfigResult: Decodable, Sendable {
    public let config: GLKVMJSONObject
}

public struct GLKVMSystemConfigShortcut: Codable, Hashable, Sendable {
    public let keys: [String]
    public let label: String

    public init(keys: [String], label: String) {
        self.keys = keys
        self.label = label
    }
}

public struct GLKVMSystemConfig: Codable, Hashable, Sendable {
    public var shortcuts: [GLKVMSystemConfigShortcut]
    public var orientation: Int
    public var streamQuality: Int
    public var videoMode: String
    public var showCursor: Bool
    public var mousePolling: Int
    public var mouseControl: Bool
    public var relativeSense: Int
    public var scrollRate: Int
    public var reverseScrolling: String
    public var keyboardControl: Bool
    public var themeMode: String
    public var mouseJiggle: Bool
    public var keymap: String
    public var gotMutedPanelTip: Bool
    public var isAbsoluteMouse: Bool
    public var fingerbotStrength: Int
    public var videoProcessing: String

    public enum CodingKeys: String, CodingKey {
        case shortcuts
        case orientation
        case streamQuality = "stream_quality"
        case videoMode = "video_mode"
        case showCursor = "show_cursor"
        case mousePolling = "mouse_polling"
        case mouseControl = "mouse_control"
        case relativeSense = "relative_sense"
        case scrollRate = "scroll_rate"
        case reverseScrolling = "reverse_scrolling"
        case keyboardControl = "keyboard_control"
        case themeMode = "theme_mode"
        case mouseJiggle = "mouse_jiggle"
        case keymap
        case gotMutedPanelTip = "got_muted_panel_tip"
        case isAbsoluteMouse = "is_absolute_mouse"
        case fingerbotStrength = "fingerbot_strength"
        case videoProcessing = "video_processing"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        shortcuts = (try? container.decode([GLKVMSystemConfigShortcut].self, forKey: .shortcuts)) ?? []
        orientation = (try? container.decode(Int.self, forKey: .orientation)) ?? 0
        streamQuality = (try? container.decode(Int.self, forKey: .streamQuality)) ?? 1
        videoMode = (try? container.decode(String.self, forKey: .videoMode)) ?? ""
        showCursor = (try? container.decode(Bool.self, forKey: .showCursor)) ?? true
        mousePolling = (try? container.decode(Int.self, forKey: .mousePolling)) ?? 10
        mouseControl = (try? container.decode(Bool.self, forKey: .mouseControl)) ?? true
        relativeSense = (try? container.decode(Int.self, forKey: .relativeSense)) ?? 10
        scrollRate = (try? container.decode(Int.self, forKey: .scrollRate)) ?? 5
        reverseScrolling = (try? container.decode(String.self, forKey: .reverseScrolling)) ?? "STANDARD"
        keyboardControl = (try? container.decode(Bool.self, forKey: .keyboardControl)) ?? true
        themeMode = (try? container.decode(String.self, forKey: .themeMode)) ?? "auto"
        mouseJiggle = (try? container.decode(Bool.self, forKey: .mouseJiggle)) ?? false
        keymap = (try? container.decode(String.self, forKey: .keymap)) ?? "en-us"
        gotMutedPanelTip = (try? container.decode(Bool.self, forKey: .gotMutedPanelTip)) ?? false
        isAbsoluteMouse = (try? container.decode(Bool.self, forKey: .isAbsoluteMouse)) ?? true
        fingerbotStrength = (try? container.decode(Int.self, forKey: .fingerbotStrength)) ?? 0
        videoProcessing = (try? container.decode(String.self, forKey: .videoProcessing)) ?? ""
    }

    /// The settings that differ from `previous`, under the device's own key names.
    public func changes(from previous: GLKVMSystemConfig) throws -> GLKVMJSONObject {
        let before = try previous.storedValues()
        return try storedValues().filter { before[$0.key] != $0.value }
    }

    /// These settings with `changes`, as `changes(from:)` returns them, put on top.
    public func applying(_ changes: GLKVMJSONObject) throws -> GLKVMSystemConfig {
        guard !changes.isEmpty else { return self }
        let merged = try storedValues().merging(changes) { _, changed in changed }
        return try SharedJSON.decode(GLKVMSystemConfig.self, from: SharedJSON.encode(merged))
    }

    private func storedValues() throws -> GLKVMJSONObject {
        try SharedJSON.decode(GLKVMJSONObject.self, from: SharedJSON.encode(self))
    }
}

public struct GLKVMHidKeymapsState: Decodable, Hashable, Sendable {
    public struct Keymaps: Decodable, Hashable, Sendable {
        public let `default`: String
        public let available: [String]
    }

    public let keymaps: Keymaps
}

public struct GLKVMStreamerState: Decodable, Hashable, Sendable {
    public struct Streamer: Decodable, Hashable, Sendable {
        public struct Source: Decodable, Hashable, Sendable {
            public let online: Bool?
            public let realResolution: String?

            public enum CodingKeys: String, CodingKey {
                case online
                case realResolution = "real_resolution"
            }

            public init(online: Bool? = nil, realResolution: String? = nil) {
                self.online = online
                self.realResolution = realResolution
            }
        }

        public struct HDMI: Decodable, Hashable, Sendable {
            public let signal: Bool?

            public enum CodingKeys: String, CodingKey {
                case signal
            }

            public init(signal: Bool? = nil) {
                self.signal = signal
            }

            public init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                if let value = try? container.decodeIfPresent(JSONValue.self, forKey: .signal) {
                    signal = value.flexibleBoolValue
                } else {
                    signal = nil
                }
            }
        }

        public let source: Source?
        public let hdmi: HDMI?

        public init(source: Source? = nil, hdmi: HDMI? = nil) {
            self.source = source
            self.hdmi = hdmi
        }
    }

    public struct Features: Decodable, Hashable, Sendable {
        public let quality: Bool
        public let resolution: Bool
        public let h264: Bool
        public let zeroDelay: Bool

        public enum CodingKeys: String, CodingKey {
            case quality
            case resolution
            case h264
            case zeroDelay = "zero_delay"
        }
    }

    public struct Limits: Decodable, Hashable, Sendable {
        public struct MinMax: Decodable, Hashable, Sendable {
            public let min: Int
            public let max: Int
        }

        public let desiredFps: MinMax
        public let h264Bitrate: MinMax
        public let h264Gop: MinMax

        public enum CodingKeys: String, CodingKey {
            case desiredFps = "desired_fps"
            case h264Bitrate = "h264_bitrate"
            case h264Gop = "h264_gop"
        }
    }

    public struct Params: Decodable, Hashable, Sendable {
        public let desiredFps: Int?
        public let quality: Int?
        public let h264Bitrate: Int?
        public let h264Gop: Int?
        public let zeroDelay: Bool?
        public let resolution: String?

        public enum CodingKeys: String, CodingKey {
            case desiredFps = "desired_fps"
            case quality
            case h264Bitrate = "h264_bitrate"
            case h264Gop = "h264_gop"
            case zeroDelay = "zero_delay"
            case resolution
        }
    }

    public let features: Features?
    public let limits: Limits?
    public let params: Params?
    public let streamer: Streamer?

    public var hasNoVideoSignal: Bool {
        if streamer?.source?.online == false { return true }
        if streamer?.hdmi?.signal == false { return true }
        if let realResolution = streamer?.source?.realResolution?.lowercased(),
           realResolution == "no_signal" || realResolution == "no_cable" {
            return true
        }
        return false
    }
}

private func decodeOptionalJSONObject(from decoder: Decoder) -> GLKVMJSONObject? {
    try? decoder.singleValueContainer().decode(GLKVMJSONObject.self)
}

public struct GLKVMDeviceInfo: Decodable, Hashable, Sendable {
    public struct Fan: Decodable, Hashable, Sendable {
        public let enabled: Bool?
        public let speedPercent: Double?
        public let rpm: Int?
        public let status: String?

        public init(enabled: Bool?, speedPercent: Double?, rpm: Int?, status: String?) {
            self.enabled = enabled
            self.speedPercent = speedPercent
            self.rpm = rpm
            self.status = status
        }

        fileprivate init(object: GLKVMJSONObject?) {
            enabled = object?["enabled"]?.flexibleBoolValue
            speedPercent = object?["speed"]?.doubleValue
                ?? object?["speed_percent"]?.doubleValue
                ?? object?["duty"]?.doubleValue
            rpm = object?["rpm"]?.intValue
            status = object?["status"]?.nonEmptyStringValue
                ?? object?["state"]?.nonEmptyStringValue
                ?? object?["mode"]?.nonEmptyStringValue
        }

        public init(from decoder: Decoder) throws {
            self.init(object: decodeOptionalJSONObject(from: decoder))
        }
    }

    public let platform: String?
    public let model: String?
    public let hardwareType: String?
    public let socTemperatureC: Double?
    public let fan: Fan?
    public let kvmdVersion: String?
    public let streamerVersion: String?
    public let kernel: String?
    public let uptimeSeconds: Double?
    public let host: String?

    public init(from decoder: Decoder) throws {
        let root = try decoder.singleValueContainer().decode(GLKVMJSONObject.self)
        let hwPlatformVal = jsonValue(in: root, path: "hw", "platform")
        let hwPlatformObj = hwPlatformVal?.objectValue

        platform = hwPlatformObj?["base"]?.nonEmptyStringValue
            ?? hwPlatformVal?.nonEmptyStringValue
            ?? root["platform"]?.nonEmptyStringValue
        model = hwPlatformObj?["model"]?.nonEmptyStringValue
            ?? root["model"]?.nonEmptyStringValue
            ?? hwPlatformObj?["base"]?.nonEmptyStringValue
        hardwareType = hwPlatformObj?["type"]?.nonEmptyStringValue
            ?? root["hardware_type"]?.nonEmptyStringValue
            ?? root["type"]?.nonEmptyStringValue

        socTemperatureC = jsonValue(in: root, path: "hw", "health", "temp", "cpu")?.doubleValue
            ?? jsonValue(in: root, path: "hw", "health", "temp", "soc")?.doubleValue
            ?? jsonValue(in: root, path: "hw", "health", "cpu_temp")?.doubleValue
            ?? jsonValue(in: root, path: "hw", "temp", "cpu")?.doubleValue
            ?? jsonValue(in: root, path: "hw", "temp")?.doubleValue
            ?? root["soc_temp"]?.doubleValue
            ?? root["socTemperatureC"]?.doubleValue
            ?? root["cpu_temp"]?.doubleValue
            ?? root["temperature"]?.doubleValue

        if let fanObject = jsonValue(in: root, path: "hw", "fan")?.objectValue
            ?? root["fan"]?.objectValue
            ?? jsonValue(in: root, path: "extras", "fan")?.objectValue {
            let parsed = Fan(object: fanObject)
            if parsed.enabled != nil || parsed.speedPercent != nil || parsed.rpm != nil || parsed.status != nil {
                fan = parsed
            } else {
                fan = nil
            }
        } else if root["fan_enabled"] != nil || root["fan_speed"] != nil || root["fan_rpm"] != nil {
            fan = Fan(
                enabled: root["fan_enabled"]?.flexibleBoolValue,
                speedPercent: root["fan_speed"]?.doubleValue,
                rpm: root["fan_rpm"]?.intValue,
                status: root["fan_status"]?.nonEmptyStringValue
            )
        } else {
            fan = nil
        }

        kvmdVersion = jsonValue(in: root, path: "system", "kvmd", "version")?.nonEmptyStringValue
            ?? jsonValue(in: root, path: "kvmd", "version")?.nonEmptyStringValue
            ?? root["kvmd_version"]?.nonEmptyStringValue
            ?? root["kvmdVersion"]?.nonEmptyStringValue
        streamerVersion = jsonValue(in: root, path: "system", "streamer", "version")?.nonEmptyStringValue
            ?? jsonValue(in: root, path: "streamer", "version")?.nonEmptyStringValue
            ?? root["streamer_version"]?.nonEmptyStringValue
            ?? root["streamerVersion"]?.nonEmptyStringValue

        let kernelValue = jsonValue(in: root, path: "system", "kernel") ?? root["kernel"]
        if let kernelObject = kernelValue?.objectValue {
            kernel = kernelObject["release"]?.nonEmptyStringValue
                ?? kernelObject["version"]?.nonEmptyStringValue
                ?? kernelObject["system"]?.nonEmptyStringValue
        } else {
            kernel = kernelValue?.nonEmptyStringValue
        }

        let uptimeValue = jsonValue(in: root, path: "system", "uptime")
            ?? root["uptime"]
            ?? root["uptime_seconds"]
            ?? root["uptimeSeconds"]
        if let uptimeObject = uptimeValue?.objectValue {
            uptimeSeconds = uptimeObject["seconds"]?.doubleValue ?? uptimeObject["uptime"]?.doubleValue
        } else {
            uptimeSeconds = uptimeValue?.doubleValue
        }

        host = jsonValue(in: root, path: "meta", "server", "host")?.nonEmptyStringValue
            ?? jsonValue(in: root, path: "system", "host")?.nonEmptyStringValue
            ?? root["host"]?.nonEmptyStringValue
    }
}

public struct GLKVMHidState: Decodable, Hashable, Sendable {
    public struct Outputs: Decodable, Hashable, Sendable {
        public let active: String?
        public let available: [String]

        public init(active: String?, available: [String]) {
            self.active = active
            self.available = available
        }
    }

    public struct KeyboardLEDs: Decodable, Hashable, Sendable {
        public let caps: Bool
        public let scroll: Bool
        public let num: Bool

        public init(caps: Bool, scroll: Bool, num: Bool) {
            self.caps = caps
            self.scroll = scroll
            self.num = num
        }
    }

    public struct Keyboard: Decodable, Hashable, Sendable {
        public let online: Bool
        public let leds: KeyboardLEDs
        public let outputs: Outputs

        public init(online: Bool, leds: KeyboardLEDs, outputs: Outputs) {
            self.online = online
            self.leds = leds
            self.outputs = outputs
        }
    }

    public struct Mouse: Decodable, Hashable, Sendable {
        public let online: Bool
        public let absolute: Bool
        public let outputs: Outputs

        public init(online: Bool, absolute: Bool, outputs: Outputs) {
            self.online = online
            self.absolute = absolute
            self.outputs = outputs
        }
    }

    public struct Jiggler: Decodable, Hashable, Sendable {
        public let enabled: Bool
        public let active: Bool
        public let interval: Double?

        public init(enabled: Bool, active: Bool, interval: Double?) {
            self.enabled = enabled
            self.active = active
            self.interval = interval
        }
    }

    public let enabled: Bool
    public let online: Bool
    public let busy: Bool
    public let connected: Bool?
    public let keyboard: Keyboard
    public let mouse: Mouse
    public let jiggler: Jiggler

    public init(from decoder: Decoder) throws {
        let root = try decoder.singleValueContainer().decode(GLKVMJSONObject.self)
        enabled = root["enabled"]?.flexibleBoolValue ?? false
        online = root["online"]?.flexibleBoolValue ?? false
        busy = root["busy"]?.flexibleBoolValue ?? false
        connected = root["connected"]?.flexibleBoolValue

        let keyboardObject = root["keyboard"]?.objectValue
        let ledsObject = keyboardObject?["leds"]?.objectValue
        keyboard = Keyboard(
            online: keyboardObject?["online"]?.flexibleBoolValue ?? false,
            leds: KeyboardLEDs(
                caps: ledsObject?["caps"]?.flexibleBoolValue ?? false,
                scroll: ledsObject?["scroll"]?.flexibleBoolValue ?? false,
                num: ledsObject?["num"]?.flexibleBoolValue ?? false
            ),
            outputs: Self.decodeOutputs(from: keyboardObject?["outputs"]?.objectValue)
        )

        let mouseObject = root["mouse"]?.objectValue
        mouse = Mouse(
            online: mouseObject?["online"]?.flexibleBoolValue ?? false,
            absolute: mouseObject?["absolute"]?.flexibleBoolValue ?? false,
            outputs: Self.decodeOutputs(from: mouseObject?["outputs"]?.objectValue)
        )

        let jigglerObject = root["jiggler"]?.objectValue
        jiggler = Jiggler(
            enabled: jigglerObject?["enabled"]?.flexibleBoolValue ?? false,
            active: jigglerObject?["active"]?.flexibleBoolValue ?? false,
            interval: jigglerObject?["interval"]?.doubleValue
        )
    }

    private static func decodeOutputs(from object: GLKVMJSONObject?) -> Outputs {
        Outputs(
            active: object?["active"]?.nonEmptyStringValue,
            available: object?["available"]?.arrayValue?.compactMap(\.nonEmptyStringValue) ?? []
        )
    }
}

public struct GLKVMGpioChannel: Decodable, Hashable, Identifiable, Sendable {
    public let channel: String
    public let name: String
    public let state: Bool?
    public let online: Bool
    public let busy: Bool
    public let supportsSwitch: Bool
    public let supportsPulse: Bool
    public let pulseDelay: Double?

    public var id: String { channel }

    public init(
        channel: String,
        name: String,
        state: Bool?,
        online: Bool,
        busy: Bool,
        supportsSwitch: Bool,
        supportsPulse: Bool,
        pulseDelay: Double?
    ) {
        self.channel = channel
        self.name = name
        self.state = state
        self.online = online
        self.busy = busy
        self.supportsSwitch = supportsSwitch
        self.supportsPulse = supportsPulse
        self.pulseDelay = pulseDelay
    }

    public init(from decoder: Decoder) throws {
        let root = try decoder.singleValueContainer().decode(GLKVMJSONObject.self)
        let id = root["channel"]?.nonEmptyStringValue
            ?? root["id"]?.nonEmptyStringValue
            ?? root["name"]?.nonEmptyStringValue
            ?? ""
        self = Self.build(channel: id, scheme: nil, state: .object(root), isOutput: root["switch"] != nil || root["pulse"] != nil)
    }

    fileprivate static func build(channel: String, scheme: GLKVMJSONObject?, state: JSONValue?, isOutput: Bool) -> Self {
        let stateObject = state?.objectValue
        let displayName = scheme?["name"]?.nonEmptyStringValue
            ?? stateObject?["name"]?.nonEmptyStringValue
            ?? channel
        let resolvedState = stateObject?["state"]?.flexibleBoolValue ?? state?.flexibleBoolValue
        let resolvedOnline: Bool
        if let explicitOnline = stateObject?["online"]?.flexibleBoolValue {
            resolvedOnline = explicitOnline
        } else if let stateObject, let onlineValue = stateObject["online"], onlineValue != .null {
            resolvedOnline = false
        } else {
            resolvedOnline = (state != nil)
        }
        let resolvedBusy = stateObject?["busy"]?.flexibleBoolValue ?? false
        let resolvedSwitch = scheme?["switch"]?.flexibleBoolValue ?? stateObject?["switch"]?.flexibleBoolValue ?? isOutput
        let pulseValue = scheme?["pulse"] ?? stateObject?["pulse"]
        let resolvedPulse: Bool
        if let boolPulse = pulseValue?.flexibleBoolValue {
            resolvedPulse = boolPulse
        } else if let pulseObject = pulseValue?.objectValue {
            resolvedPulse = pulseObject["enabled"]?.flexibleBoolValue ?? true
        } else {
            resolvedPulse = false
        }
        let resolvedDelay = pulseValue?.objectValue?["delay"]?.doubleValue
            ?? scheme?["delay"]?.doubleValue
            ?? stateObject?["delay"]?.doubleValue
        return GLKVMGpioChannel(
            channel: channel,
            name: displayName,
            state: resolvedState,
            online: resolvedOnline,
            busy: resolvedBusy,
            supportsSwitch: resolvedSwitch,
            supportsPulse: resolvedPulse,
            pulseDelay: resolvedDelay
        )
    }
}

public struct GLKVMGpioState: Decodable, Hashable, Sendable {
    public let inputs: [GLKVMGpioChannel]
    public let outputs: [GLKVMGpioChannel]

    public init(from decoder: Decoder) throws {
        let root = try decoder.singleValueContainer().decode(GLKVMJSONObject.self)
        let schemeRoot = jsonValue(in: root, path: "model", "scheme")?.objectValue
            ?? root["scheme"]?.objectValue
        let stateRoot = root["state"]?.objectValue ?? root

        inputs = Self.decodeChannels(
            schemeValue: schemeRoot?["inputs"],
            stateValue: stateRoot["inputs"],
            isOutput: false
        )
        outputs = Self.decodeChannels(
            schemeValue: schemeRoot?["outputs"],
            stateValue: stateRoot["outputs"],
            isOutput: true
        )
    }

    private static func decodeChannels(schemeValue: JSONValue?, stateValue: JSONValue?, isOutput: Bool) -> [GLKVMGpioChannel] {
        let schemeEntries = normalizeChannelEntries(schemeValue)
        let stateEntries = normalizeChannelEntries(stateValue)

        var schemeByChannel: [String: GLKVMJSONObject] = [:]
        for (channel, value) in schemeEntries {
            if let object = value.objectValue {
                schemeByChannel[channel] = object
            }
        }

        var stateByChannel: [String: JSONValue] = [:]
        for (channel, value) in stateEntries {
            stateByChannel[channel] = value
        }

        var orderedChannels: [String] = []
        var seen: Set<String> = []
        for (channel, _) in schemeEntries where seen.insert(channel).inserted {
            orderedChannels.append(channel)
        }
        for (channel, _) in stateEntries where seen.insert(channel).inserted {
            orderedChannels.append(channel)
        }

        return orderedChannels.map { channel in
            GLKVMGpioChannel.build(
                channel: channel,
                scheme: schemeByChannel[channel],
                state: stateByChannel[channel],
                isOutput: isOutput
            )
        }
    }

    private static func normalizeChannelEntries(_ value: JSONValue?) -> [(String, JSONValue)] {
        if let object = value?.objectValue {
            return object
                .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
                .map { ($0.key, $0.value) }
        }
        if let array = value?.arrayValue {
            return array.compactMap { item in
                guard let object = item.objectValue else { return nil }
                guard let channel = object["channel"]?.nonEmptyStringValue
                    ?? object["id"]?.nonEmptyStringValue
                    ?? object["name"]?.nonEmptyStringValue else {
                    return nil
                }
                return (channel, item)
            }
        }
        return []
    }
}

extension GLKVMClient {
    public func getSystemConfig() async throws -> GLKVMSystemConfig {
        let response = try await request(
            method: "GET",
            path: "api/system/get_config",
            cachePolicy: .reloadIgnoringLocalCacheData,
            responseType: GLKVMResponse<GLKVMSystemGetConfigResult>.self
        )

        return response.result.config
    }

    public func getStoredSystemConfig() async throws -> GLKVMJSONObject {
        let response = try await request(
            method: "GET",
            path: "api/system/get_config",
            cachePolicy: .reloadIgnoringLocalCacheData,
            responseType: GLKVMResponse<GLKVMSystemStoredConfigResult>.self
        )

        return response.result.config
    }

    private func updateStoredSystemConfig<Result: Decodable>(
        applying changes: GLKVMJSONObject,
        responseType: Result.Type
    ) async throws -> Result {
        var stored = try await getStoredSystemConfig()
        stored.merge(changes) { _, changed in changed }

        return try await request(
            method: "POST",
            path: "api/system/set_config",
            body: try SharedJSON.encode(stored),
            contentType: "application/json",
            responseType: responseType
        )
    }

    /// Saves what changed between `previous` and `config`.
    ///
    /// The device keeps the web console's settings in one JSON object, and `set_config` replaces
    /// that object with the request body. So the stored object is read first and only the changed
    /// keys are replaced in it. Settings Overlook has no field for, a setting changed in the web
    /// console since `previous` was read, and keys the device never stored all stay as they are.
    public func setSystemConfig(_ config: GLKVMSystemConfig, changedFrom previous: GLKVMSystemConfig) async throws -> GLKVMSystemConfig {
        let changes = try config.changes(from: previous)
        guard !changes.isEmpty else { return config }

        let response = try await updateStoredSystemConfig(
            applying: changes,
            responseType: GLKVMResponse<GLKVMSystemGetConfigResult>.self
        )

        return response.result.config
    }

    public func setStoredSystemConfigValues(_ changes: GLKVMJSONObject) async throws -> GLKVMJSONObject {
        guard !changes.isEmpty else { return try await getStoredSystemConfig() }

        let response = try await updateStoredSystemConfig(
            applying: changes,
            responseType: GLKVMResponse<GLKVMSystemStoredConfigResult>.self
        )

        return response.result.config
    }

    @discardableResult
    public func syncThemeMode(_ mode: String) async throws -> Bool {
        var stored = try await getStoredSystemConfig()
        if stored["theme_mode"] == .string(mode) {
            return false
        }
        stored["theme_mode"] = .string(mode)
        _ = try await request(
            method: "POST",
            path: "api/system/set_config",
            body: try SharedJSON.encode(stored),
            contentType: "application/json",
            responseType: GLKVMResponse<GLKVMSystemStoredConfigResult>.self
        )
        return true
    }

    public func getDeviceInfo(fields: [String]? = nil) async throws -> GLKVMDeviceInfo {
        var query: [URLQueryItem] = []
        if let fields, !fields.isEmpty {
            query.append(URLQueryItem(name: "fields", value: fields.joined(separator: ",")))
        }
        let response = try await request(
            method: "GET",
            path: "api/info",
            query: query,
            cachePolicy: .reloadIgnoringLocalCacheData,
            responseType: GLKVMResponse<GLKVMDeviceInfo>.self
        )
        return response.result
    }

    public func getStreamerState() async throws -> GLKVMStreamerState {
        let response = try await request(
            method: "GET",
            path: "api/streamer",
            cachePolicy: .reloadIgnoringLocalCacheData,
            responseType: GLKVMResponse<GLKVMStreamerState>.self
        )
        return response.result
    }

    public func setStreamerParams(_ params: [String: String]) async throws {
        try await postFormQuery(
            path: "api/streamer/set_params",
            query: params.map { URLQueryItem(name: $0.key, value: $0.value) }
        )
    }

    public func resetStreamer() async throws {
        _ = try await request(
            method: "POST",
            path: "api/streamer/reset",
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
    }

    public func setHIDParams(_ params: [String: String]) async throws {
        try await postFormQuery(
            path: "api/hid/set_params",
            query: params.map { URLQueryItem(name: $0.key, value: $0.value) }
        )
    }

    public func getHidState() async throws -> GLKVMJSONObject {
        let response = try await request(
            method: "GET",
            path: "api/hid",
            responseType: GLKVMResponse<GLKVMJSONObject>.self
        )
        return response.result
    }

    public func getHidHardwareState() async throws -> GLKVMHidState {
        let response = try await request(
            method: "GET",
            path: "api/hid",
            cachePolicy: .reloadIgnoringLocalCacheData,
            responseType: GLKVMResponse<GLKVMHidState>.self
        )
        return response.result
    }

    public func setHidConnected(_ connected: Bool) async throws {
        try await postFormQuery(
            path: "api/hid/set_connected",
            query: [URLQueryItem(name: "connected", value: connected ? "true" : "false")]
        )
    }

    public func resetHid() async throws {
        _ = try await request(
            method: "POST",
            path: "api/hid/reset",
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
    }

    public func getHidKeymaps() async throws -> GLKVMHidKeymapsState {
        let response = try await request(
            method: "GET",
            path: "api/hid/keymaps",
            responseType: GLKVMResponse<GLKVMHidKeymapsState>.self
        )
        return response.result
    }

    public func getGpioState() async throws -> GLKVMGpioState {
        let response = try await request(
            method: "GET",
            path: "api/gpio",
            cachePolicy: .reloadIgnoringLocalCacheData,
            responseType: GLKVMResponse<GLKVMGpioState>.self
        )
        return response.result
    }

    public func setGpioSwitch(channel: String, state: Bool) async throws {
        try await postFormQuery(
            path: "api/gpio/switch",
            query: [
                URLQueryItem(name: "channel", value: channel),
                URLQueryItem(name: "state", value: state ? "true" : "false"),
            ]
        )
    }

    public func pulseGpio(channel: String, delay: Double? = nil) async throws {
        var query = [URLQueryItem(name: "channel", value: channel)]
        if let delay {
            query.append(URLQueryItem(name: "delay", value: String(delay)))
        }
        try await postFormQuery(path: "api/gpio/pulse", query: query)
    }
}
