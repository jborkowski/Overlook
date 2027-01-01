import Foundation
import OSLog
import Synchronization

private let glkvmLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "me.thebo.Overlook", category: "glkvm")

typealias GLKVMJSONObject = [String: JSONValue]

struct GLKVMResponse<Result: Decodable>: Decodable {
    let ok: Bool
    let result: Result
}

extension GLKVMResponse: Sendable where Result: Sendable {}

struct GLKVMEmptyResult: Decodable, Sendable {}

struct GLKVMInitStatus: Decodable, Sendable {
    let countryCode: String
    let isInited: Bool

    enum CodingKeys: String, CodingKey {
        case countryCode = "country_code"
        case isInited = "is_inited"
    }
}

struct GLKVMSystemGetConfigResult: Decodable, Sendable {
    let config: GLKVMSystemConfig
}

/// The settings object exactly as the device stores it, with the keys Overlook has no field for.
struct GLKVMSystemStoredConfigResult: Decodable, Sendable {
    let config: GLKVMJSONObject
}

struct GLKVMSystemConfigShortcut: Codable, Hashable, Sendable {
    let keys: [String]
    let label: String
}

struct GLKVMSystemConfig: Codable, Hashable, Sendable {
    var shortcuts: [GLKVMSystemConfigShortcut]
    var orientation: Int
    var streamQuality: Int
    var videoMode: String
    var showCursor: Bool
    var mousePolling: Int
    var mouseControl: Bool
    var relativeSense: Int
    var scrollRate: Int
    var reverseScrolling: String
    var keyboardControl: Bool
    var themeMode: String
    var mouseJiggle: Bool
    var keymap: String
    var gotMutedPanelTip: Bool
    var isAbsoluteMouse: Bool
    var fingerbotStrength: Int
    var videoProcessing: String

    enum CodingKeys: String, CodingKey {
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

    init(from decoder: Decoder) throws {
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
    func changes(from previous: GLKVMSystemConfig) throws -> GLKVMJSONObject {
        let before = try previous.storedValues()
        return try storedValues().filter { before[$0.key] != $0.value }
    }

    /// These settings with `changes`, as `changes(from:)` returns them, put on top.
    func applying(_ changes: GLKVMJSONObject) throws -> GLKVMSystemConfig {
        guard !changes.isEmpty else { return self }
        let merged = try storedValues().merging(changes) { _, changed in changed }
        return try SharedJSON.decode(GLKVMSystemConfig.self, from: SharedJSON.encode(merged))
    }

    private func storedValues() throws -> GLKVMJSONObject {
        try SharedJSON.decode(GLKVMJSONObject.self, from: SharedJSON.encode(self))
    }
}

struct GLKVMTurnCredentials: Decodable, Sendable {
    let password: String
    let ttl: Int
    let uris: [String]
    let username: String
}

struct GLKVMHidKeymapsState: Decodable, Hashable, Sendable {
    struct Keymaps: Decodable, Hashable, Sendable {
        let `default`: String
        let available: [String]
    }

    let keymaps: Keymaps
}

struct GLKVMStreamerState: Decodable, Hashable, Sendable {
    struct Features: Decodable, Hashable, Sendable {
        let quality: Bool
        let resolution: Bool
        let h264: Bool
        let zeroDelay: Bool

        enum CodingKeys: String, CodingKey {
            case quality
            case resolution
            case h264
            case zeroDelay = "zero_delay"
        }
    }

    struct Limits: Decodable, Hashable, Sendable {
        struct MinMax: Decodable, Hashable, Sendable {
            let min: Int
            let max: Int
        }

        let desiredFps: MinMax
        let h264Bitrate: MinMax
        let h264Gop: MinMax

        enum CodingKeys: String, CodingKey {
            case desiredFps = "desired_fps"
            case h264Bitrate = "h264_bitrate"
            case h264Gop = "h264_gop"
        }
    }

    struct Params: Decodable, Hashable, Sendable {
        let desiredFps: Int?
        let quality: Int?
        let h264Bitrate: Int?
        let h264Gop: Int?
        let zeroDelay: Bool?
        let resolution: String?

        enum CodingKeys: String, CodingKey {
            case desiredFps = "desired_fps"
            case quality
            case h264Bitrate = "h264_bitrate"
            case h264Gop = "h264_gop"
            case zeroDelay = "zero_delay"
            case resolution
        }
    }

    let features: Features?
    let limits: Limits?
    let params: Params?
}

struct GLKVMMSDPartitionDevice: Decodable, Hashable, Sendable {
    let path: String
    let size: Int
    let uuid: String
    let filesystem: String
    let label: String
    let isCurrent: Bool

    enum CodingKeys: String, CodingKey {
        case path
        case size
        case uuid
        case filesystem
        case label
        case isCurrent = "is_current"
    }
}

struct GLKVMMSDPartitionShowResult: Decodable, Hashable, Sendable {
    let devices: [String: GLKVMMSDPartitionDevice]
}

struct GLKVMMSDWriteImageInfo: Decodable, Hashable, Sendable {
    let name: String
    let size: Int
    let written: Int
}

struct GLKVMMSDWriteResult: Decodable, Hashable, Sendable {
    let image: GLKVMMSDWriteImageInfo
}

struct GLKVMWebSocketEvent: Decodable, Hashable, Sendable {
    let eventType: String
    let event: JSONValue?

    enum CodingKeys: String, CodingKey {
        case eventType = "event_type"
        case event
    }
}

struct GLKVMWebSocketSend: Encodable, Sendable {
    let eventType: String
    let event: JSONValue

    enum CodingKeys: String, CodingKey {
        case eventType = "event_type"
        case event
    }
}

struct GLKVMAuthLoginResult: Decodable, Sendable {
    let token: String?

    enum CodingKeys: String, CodingKey {
        case token
        case authToken = "auth_token"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        token = try container.decodeIfPresent(String.self, forKey: .token)
            ?? container.decodeIfPresent(String.self, forKey: .authToken)
    }
}

struct GLKVMTwoFactorStatus: Decodable, Sendable {
    let enabled: Bool
}

private func decodeOptionalJSONObject(from decoder: Decoder) -> GLKVMJSONObject? {
    try? decoder.singleValueContainer().decode(GLKVMJSONObject.self)
}

struct GLKVMDeviceInfo: Decodable, Hashable, Sendable {
    struct Fan: Decodable, Hashable, Sendable {
        let enabled: Bool?
        let speedPercent: Double?
        let rpm: Int?
        let status: String?

        init(enabled: Bool?, speedPercent: Double?, rpm: Int?, status: String?) {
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

        init(from decoder: Decoder) throws {
            self.init(object: decodeOptionalJSONObject(from: decoder))
        }
    }

    let platform: String?
    let model: String?
    let hardwareType: String?
    let socTemperatureC: Double?
    let fan: Fan?
    let kvmdVersion: String?
    let streamerVersion: String?
    let kernel: String?
    let uptimeSeconds: Double?
    let host: String?

    init(from decoder: Decoder) throws {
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

struct GLKVMHidState: Decodable, Hashable, Sendable {
    struct Outputs: Decodable, Hashable, Sendable {
        let active: String?
        let available: [String]
    }

    struct KeyboardLEDs: Decodable, Hashable, Sendable {
        let caps: Bool
        let scroll: Bool
        let num: Bool
    }

    struct Keyboard: Decodable, Hashable, Sendable {
        let online: Bool
        let leds: KeyboardLEDs
        let outputs: Outputs
    }

    struct Mouse: Decodable, Hashable, Sendable {
        let online: Bool
        let absolute: Bool
        let outputs: Outputs
    }

    struct Jiggler: Decodable, Hashable, Sendable {
        let enabled: Bool
        let active: Bool
        let interval: Double?
    }

    let enabled: Bool
    let online: Bool
    let busy: Bool
    let connected: Bool?
    let keyboard: Keyboard
    let mouse: Mouse
    let jiggler: Jiggler

    init(from decoder: Decoder) throws {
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

struct GLKVMMSDHardwareSummary: Decodable, Hashable, Sendable {
    let enabled: Bool
    let online: Bool
    let busy: Bool
    let connected: Bool?
    let cdrom: Bool?
    let rw: Bool?
    let image: String?
    let storageSize: Int64?
    let storageFree: Int64?

    init(from decoder: Decoder) throws {
        let root = try decoder.singleValueContainer().decode(GLKVMJSONObject.self)
        let parsedOnline = root["online"]?.flexibleBoolValue ?? false
        online = parsedOnline
        enabled = root["enabled"]?.flexibleBoolValue ?? parsedOnline
        busy = root["busy"]?.flexibleBoolValue ?? false

        let drive = root["drive"]?.objectValue
        let partition = root["drive_partition"]?.objectValue
        if let direct = root["connected"]?.flexibleBoolValue {
            connected = direct
        } else {
            let driveConnected = drive?["connected"]?.flexibleBoolValue
            let partitionConnected = partition?["connected"]?.flexibleBoolValue
            if driveConnected == true || partitionConnected == true {
                connected = true
            } else if driveConnected != nil || partitionConnected != nil {
                connected = false
            } else {
                connected = nil
            }
        }

        cdrom = root["cdrom"]?.flexibleBoolValue ?? drive?["cdrom"]?.flexibleBoolValue
        rw = root["rw"]?.flexibleBoolValue ?? drive?["rw"]?.flexibleBoolValue

        let imageValue = root["image"] ?? drive?["image"]
        image = imageValue?.objectValue?["name"]?.nonEmptyStringValue ?? imageValue?.nonEmptyStringValue

        let storage = root["storage"]?.objectValue
        let firstPart = storage?["parts"]?.objectValue?
            .sorted(by: { $0.key < $1.key })
            .compactMap { $0.value.objectValue }
            .first
        storageSize = root["storage_size"]?.int64Value
            ?? root["storageSize"]?.int64Value
            ?? storage?["size"]?.int64Value
            ?? firstPart?["size"]?.int64Value
        storageFree = root["storage_free"]?.int64Value
            ?? root["storageFree"]?.int64Value
            ?? storage?["free"]?.int64Value
            ?? firstPart?["free"]?.int64Value
    }
}

struct GLKVMGpioChannel: Decodable, Hashable, Identifiable, Sendable {
    let channel: String
    let name: String
    let state: Bool?
    let online: Bool
    let busy: Bool
    let supportsSwitch: Bool
    let supportsPulse: Bool
    let pulseDelay: Double?

    var id: String { channel }

    init(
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

    init(from decoder: Decoder) throws {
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

struct GLKVMGpioState: Decodable, Hashable, Sendable {
    let inputs: [GLKVMGpioChannel]
    let outputs: [GLKVMGpioChannel]

    init(from decoder: Decoder) throws {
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

private func jsonValue(in object: GLKVMJSONObject?, path: String...) -> JSONValue? {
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

private extension JSONValue {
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

private enum SharedJSON {
    private static let encoder = JSONEncoder()
    private static let decoder = JSONDecoder()

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try decoder.decode(type, from: data)
    }
}

final class GLKVMClient: @unchecked Sendable {
    enum ClientError: Error, Sendable {
        case invalidBaseURL
        case invalidURL
        case httpError(statusCode: Int, body: String?)
        case decodingFailed
    }

    let baseURL: URL
    private let _authToken: Mutex<String?>

    var authToken: String? {
        get { _authToken.withLock { $0 } }
        set { _authToken.withLock { $0 = newValue } }
    }

    private let session: URLSession
    private let trustDelegate: DeviceTLSDelegate?

    /// With `allowInsecureTLS`, the device's self-signed certificate is accepted if it matches
    /// the pin for `host:port` (see `DeviceTLSDelegate`); otherwise the system's checks apply.
    init(host: String, port: Int = 443, authToken: String? = nil, allowInsecureTLS: Bool = true,
         configuration: URLSessionConfiguration = .default, defaults: UserDefaults = .standard) throws {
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

    func invalidate() {
        session.invalidateAndCancel()
    }

    /// Fingerprint of the certificate this client's connections presented, nil before the
    /// first TLS connection and for plain HTTP.
    var serverCertificateFingerprint: String? {
        trustDelegate?.observedFingerprint
    }

    /// Runs a request; one the certificate pin stopped throws `DeviceCertificateMismatch`
    /// instead of a generic cancellation.
    private func perform(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch {
            if let mismatch = trustDelegate?.mismatch {
                throw mismatch
            }
            throw error
        }
    }

    static func defaultHTTPScheme(for port: Int) -> String {
        switch port {
        case 80, 8080:
            return "http"
        default:
            return "https"
        }
    }

    static func defaultWebSocketScheme(for port: Int) -> String {
        defaultHTTPScheme(for: port) == "https" ? "wss" : "ws"
    }

    convenience init(device: KVMDevice, allowInsecureTLS: Bool = true,
                     configuration: URLSessionConfiguration = .default,
                     defaults: UserDefaults = .standard) throws {
        try self.init(host: device.host, port: device.port, authToken: device.authToken.isEmpty ? nil : device.authToken, allowInsecureTLS: allowInsecureTLS, configuration: configuration, defaults: defaults)
    }

    private func makeURL(path: String, queryItems: [URLQueryItem] = []) throws -> URL {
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

    private func performValidated(_ request: URLRequest, extractErrorMessage: Bool = true) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await perform(request)
        guard let http = response as? HTTPURLResponse else {
            throw ClientError.decodingFailed
        }
        guard (200...299).contains(http.statusCode) else {
            throw Self.httpError(statusCode: http.statusCode, data: data, extractMessage: extractErrorMessage)
        }
        return (data, http)
    }

    private func send(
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

    private func request<Response: Decodable>(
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

    private func postFormQuery(path: String, query: [URLQueryItem]) async throws {
        _ = try await request(
            method: "POST",
            path: path,
            query: query,
            body: Data(),
            contentType: "application/x-www-form-urlencoded",
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
    }

    func isInited() async throws -> GLKVMInitStatus {
        let response = try await request(
            method: "GET",
            path: "api/init/is_inited",
            responseType: GLKVMResponse<GLKVMInitStatus>.self
        )

        return response.result
    }

    func authCheck() async throws {
        _ = try await request(
            method: "GET",
            path: "api/auth/check",
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
    }

    /// Whether the device asks for a 2FA code at login. Answered without a session.
    /// Firmware without this endpoint (404) does not use 2FA. Any other error reply says
    /// nothing about 2FA and returns nil, which must not be read as "off".
    func isTwoFactorEnabled() async throws -> Bool? {
        do {
            let response = try await request(
                method: "GET",
                path: "api/2fa/is_enabled",
                responseType: GLKVMResponse<GLKVMTwoFactorStatus>.self
            )
            return response.ok ? response.result.enabled : nil
        } catch ClientError.httpError(let statusCode, _) {
            return statusCode == 404 ? false : nil
        } catch ClientError.decodingFailed {
            return nil
        }
    }

    /// With 2FA enabled the device expects the code appended to the password, as its own
    /// login page sends it.
    func authLogin(user: String = "admin", password: String, twoFactorCode: String? = nil) async throws -> String {
        let passwd = password + (twoFactorCode ?? "")
        let boundary = "----OverlookBoundary\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8) ?? Data())
        body.append("Content-Disposition: form-data; name=\"user\"\r\n\r\n".data(using: .utf8) ?? Data())
        body.append("\(user)\r\n".data(using: .utf8) ?? Data())
        body.append("--\(boundary)\r\n".data(using: .utf8) ?? Data())
        body.append("Content-Disposition: form-data; name=\"passwd\"\r\n\r\n".data(using: .utf8) ?? Data())
        body.append("\(passwd)\r\n".data(using: .utf8) ?? Data())
        body.append("--\(boundary)--\r\n".data(using: .utf8) ?? Data())

        let url = try makeURL(path: "api/auth/login")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let (data, http) = try await performValidated(request, extractErrorMessage: false)

        if let wrapped = try? SharedJSON.decode(GLKVMResponse<GLKVMAuthLoginResult>.self, from: data) {
            if let token = wrapped.result.token, !token.isEmpty {
                return token
            }
            if wrapped.ok == false {
                let bodyString = String(data: data, encoding: .utf8)
                throw ClientError.httpError(statusCode: http.statusCode, body: bodyString)
            }
        }

        if let token = authTokenFromSetCookieHeaders(in: http, for: url) {
            return token
        }

        glkvmLogger.error("login succeeded but no auth token was found for \(url.path, privacy: .public) (status=\(http.statusCode), bytes=\(data.count))")
        throw ClientError.decodingFailed
    }

    func getSystemConfig() async throws -> GLKVMSystemConfig {
        let response = try await request(
            method: "GET",
            path: "api/system/get_config",
            cachePolicy: .reloadIgnoringLocalCacheData,
            responseType: GLKVMResponse<GLKVMSystemGetConfigResult>.self
        )

        return response.result.config
    }

    func getStoredSystemConfig() async throws -> GLKVMJSONObject {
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
    func setSystemConfig(_ config: GLKVMSystemConfig, changedFrom previous: GLKVMSystemConfig) async throws -> GLKVMSystemConfig {
        let changes = try config.changes(from: previous)
        guard !changes.isEmpty else { return config }

        let response = try await updateStoredSystemConfig(
            applying: changes,
            responseType: GLKVMResponse<GLKVMSystemGetConfigResult>.self
        )

        return response.result.config
    }

    func setStoredSystemConfigValues(_ changes: GLKVMJSONObject) async throws -> GLKVMJSONObject {
        guard !changes.isEmpty else { return try await getStoredSystemConfig() }

        let response = try await updateStoredSystemConfig(
            applying: changes,
            responseType: GLKVMResponse<GLKVMSystemStoredConfigResult>.self
        )

        return response.result.config
    }

    func getDeviceInfo(fields: [String]? = nil) async throws -> GLKVMDeviceInfo {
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

    func getStreamerState() async throws -> GLKVMStreamerState {
        let response = try await request(
            method: "GET",
            path: "api/streamer",
            responseType: GLKVMResponse<GLKVMStreamerState>.self
        )
        return response.result
    }

    func setStreamerParams(_ params: [String: String]) async throws {
        try await postFormQuery(
            path: "api/streamer/set_params",
            query: params.map { URLQueryItem(name: $0.key, value: $0.value) }
        )
    }

    func setHIDParams(_ params: [String: String]) async throws {
        try await postFormQuery(
            path: "api/hid/set_params",
            query: params.map { URLQueryItem(name: $0.key, value: $0.value) }
        )
    }

    func getTurnCredentials() async throws -> GLKVMTurnCredentials {
        let response = try await request(
            method: "GET",
            path: "api/turn/get_turn",
            responseType: GLKVMResponse<GLKVMTurnCredentials>.self
        )

        return response.result
    }

    func websocketURL() throws -> URL {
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

private func authTokenFromSetCookieHeaders(in response: HTTPURLResponse, for url: URL) -> String? {
    var headerFields: [String: String] = [:]
    for (key, value) in response.allHeaderFields {
        headerFields[String(describing: key)] = String(describing: value)
    }

    return HTTPCookie
        .cookies(withResponseHeaderFields: headerFields, for: url)
        .first(where: { $0.name == "auth_token" })?
        .value
}

extension GLKVMClient.ClientError: CustomStringConvertible {
    var description: String {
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
    private func requestData(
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
}

extension GLKVMClient {
    func getEDID() async throws -> String {
        let data = try await requestData(
            method: "GET",
            path: "api/upgrade/get_edid"
        )

        if let wrapped = try? SharedJSON.decode(GLKVMResponse<String>.self, from: data) {
            return wrapped.result
        }

        if let wrapped = try? SharedJSON.decode(GLKVMResponse<GLKVMJSONObject>.self, from: data) {
            if case .string(let s) = wrapped.result["edid"] {
                return s
            }
            if case .string(let s) = wrapped.result["EDID"] {
                return s
            }
        }

        if let s = String(data: data, encoding: .utf8) {
            return s
        }

        throw ClientError.decodingFailed
    }

    func setEDID(_ edid: String) async throws {
        let boundary = "----geckoformboundary\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8) ?? Data())
        body.append("Content-Disposition: form-data; name=\"edid\"\r\n\r\n".data(using: .utf8) ?? Data())
        body.append("\(edid)\r\n".data(using: .utf8) ?? Data())
        body.append("--\(boundary)--\r\n".data(using: .utf8) ?? Data())

        _ = try await requestData(
            method: "POST",
            path: "api/upgrade/edid",
            body: body,
            contentType: "multipart/form-data; boundary=\(boundary)"
        )
    }
}

extension GLKVMClient {
    func getHidState() async throws -> GLKVMJSONObject {
        let response = try await request(
            method: "GET",
            path: "api/hid",
            responseType: GLKVMResponse<GLKVMJSONObject>.self
        )
        return response.result
    }

    func getHidHardwareState() async throws -> GLKVMHidState {
        let response = try await request(
            method: "GET",
            path: "api/hid",
            cachePolicy: .reloadIgnoringLocalCacheData,
            responseType: GLKVMResponse<GLKVMHidState>.self
        )
        return response.result
    }

    func setHidConnected(_ connected: Bool) async throws {
        try await postFormQuery(
            path: "api/hid/set_connected",
            query: [URLQueryItem(name: "connected", value: connected ? "true" : "false")]
        )
    }

    func resetHid() async throws {
        _ = try await request(
            method: "POST",
            path: "api/hid/reset",
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
    }

    func getHidKeymaps() async throws -> GLKVMHidKeymapsState {
        let response = try await request(
            method: "GET",
            path: "api/hid/keymaps",
            responseType: GLKVMResponse<GLKVMHidKeymapsState>.self
        )
        return response.result
    }

    func hidPrint(text: String, keymap: String? = nil, limit: Int? = nil, slow: Bool? = nil) async throws {
        var query: [URLQueryItem] = []
        if let keymap {
            query.append(URLQueryItem(name: "keymap", value: keymap))
        }
        if let limit {
            query.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        if let slow {
            query.append(URLQueryItem(name: "slow", value: slow ? "true" : "false"))
        }
        let body = text.data(using: .utf8) ?? Data()
        _ = try await request(
            method: "POST",
            path: "api/hid/print",
            query: query,
            body: body,
            contentType: "text/plain; charset=utf-8",
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
    }

    func sendHidShortcut(keys: [String]) async throws {
        try await postFormQuery(
            path: "api/hid/events/send_shortcut",
            query: [URLQueryItem(name: "keys", value: keys.joined(separator: ","))]
        )
    }

    func sendHidKey(key: String, state: Bool? = nil, finish: Bool? = nil) async throws {
        var query: [URLQueryItem] = [URLQueryItem(name: "key", value: key)]
        if let state {
            query.append(URLQueryItem(name: "state", value: state ? "true" : "false"))
        }
        if let finish {
            query.append(URLQueryItem(name: "finish", value: finish ? "true" : "false"))
        }
        try await postFormQuery(path: "api/hid/events/send_key", query: query)
    }

    func sendHidMouseButton(button: String, state: Bool? = nil) async throws {
        var query: [URLQueryItem] = [URLQueryItem(name: "button", value: button)]
        if let state {
            query.append(URLQueryItem(name: "state", value: state ? "true" : "false"))
        }
        try await postFormQuery(path: "api/hid/events/send_mouse_button", query: query)
    }

    func sendHidMouseMove(toX: Int, toY: Int) async throws {
        try await postFormQuery(
            path: "api/hid/events/send_mouse_move",
            query: [
                URLQueryItem(name: "to_x", value: String(toX)),
                URLQueryItem(name: "to_y", value: String(toY)),
            ]
        )
    }

    func sendHidMouseRelative(deltaX: Int, deltaY: Int) async throws {
        try await postFormQuery(
            path: "api/hid/events/send_mouse_relative",
            query: [
                URLQueryItem(name: "delta_x", value: String(deltaX)),
                URLQueryItem(name: "delta_y", value: String(deltaY)),
            ]
        )
    }

    func sendHidMouseWheel(deltaX: Int, deltaY: Int) async throws {
        try await postFormQuery(
            path: "api/hid/events/send_mouse_wheel",
            query: [
                URLQueryItem(name: "delta_x", value: String(deltaX)),
                URLQueryItem(name: "delta_y", value: String(deltaY)),
            ]
        )
    }
}

extension GLKVMClient {
    func getMsdState() async throws -> GLKVMJSONObject {
        let response = try await request(
            method: "GET",
            path: "api/msd",
            cachePolicy: .reloadIgnoringLocalCacheData,
            responseType: GLKVMResponse<GLKVMJSONObject>.self
        )
        guard response.ok else { throw MediaTransferError.rejected }
        return response.result
    }

    func getMsdHardwareSummary() async throws -> GLKVMMSDHardwareSummary {
        let response = try await request(
            method: "GET",
            path: "api/msd",
            cachePolicy: .reloadIgnoringLocalCacheData,
            responseType: GLKVMResponse<GLKVMMSDHardwareSummary>.self
        )
        guard response.ok else { throw MediaTransferError.rejected }
        return response.result
    }

    func setMsdParams(image: String? = nil, cdrom: Bool? = nil, rw: Bool? = nil) async throws {
        var query: [URLQueryItem] = []
        if let image {
            query.append(URLQueryItem(name: "image", value: image))
        }
        if let cdrom {
            query.append(URLQueryItem(name: "cdrom", value: cdrom ? "true" : "false"))
        }
        if let rw {
            query.append(URLQueryItem(name: "rw", value: rw ? "true" : "false"))
        }
        let response = try await request(
            method: "POST",
            path: "api/msd/set_params",
            query: query,
            body: Data(),
            contentType: "application/x-www-form-urlencoded",
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
        guard response.ok else { throw MediaTransferError.rejected }
    }

    func setMsdConnected(_ connected: Bool) async throws {
        let response = try await request(
            method: "POST",
            path: "api/msd/set_connected",
            query: [URLQueryItem(name: "connected", value: connected ? "true" : "false")],
            body: Data(),
            contentType: "application/x-www-form-urlencoded",
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
        guard response.ok else { throw MediaTransferError.rejected }
    }

    func msdPartitionShow() async throws -> GLKVMMSDPartitionShowResult {
        let response = try await request(
            method: "GET",
            path: "api/msd/partition_show",
            responseType: GLKVMResponse<GLKVMMSDPartitionShowResult>.self
        )
        return response.result
    }

    func msdPartitionConnect() async throws {
        let response = try await request(
            method: "POST",
            path: "api/msd/partition_connect",
            query: [URLQueryItem(name: "path", value: "/dev/block/by-name/media")],
            body: Data(),
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
        guard response.ok else { throw MediaTransferError.rejected }
    }

    func msdPartitionDisconnect() async throws {
        let response = try await request(
            method: "POST",
            path: "api/msd/partition_disconnect",
            body: Data(),
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
        guard response.ok else { throw MediaTransferError.rejected }
    }

    func msdPartitionFormat(path: String) async throws {
        _ = try await request(
            method: "GET",
            path: "api/msd/partition_format",
            query: [URLQueryItem(name: "path", value: path)],
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
    }

    // Large media must not share the control session's short resource timeout or
    // accumulate the contents of multi-gigabyte images in memory.
    private func mediaSession() -> URLSession {
        let config = session.configuration
        config.timeoutIntervalForRequest = 90
        config.timeoutIntervalForResource = 24 * 60 * 60
        config.urlCache = nil
        config.httpCookieStorage = nil
        return URLSession(configuration: config, delegate: trustDelegate, delegateQueue: nil)
    }

    private func mediaRequest(_ path: String, image: String, upload: Bool) throws -> URLRequest {
        var query = [URLQueryItem(name: "image", value: image)]
        if upload {
            query += [URLQueryItem(name: "prefix", value: ""), URLQueryItem(name: "remove_incomplete", value: "1")]
        }
        let url = try makeURL(path: path, queryItems: query)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 90)
        if let authToken, !authToken.isEmpty {
            request.setValue("auth_token=\(authToken)", forHTTPHeaderField: "Cookie")
        }
        if upload {
            request.httpMethod = "POST"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    func uploadMedia(file: URL, name: String, size: Int64,
                     progress: @escaping @Sendable (Int64) -> Void) async throws {
        let media = mediaSession()
        defer { media.invalidateAndCancel() }
        let request = try mediaRequest("api/msd/write", image: name, upload: true)
        let (data, response) = try await media.upload(for: request, fromFile: file,
                                                      delegate: MediaTransferDelegate(progress))
        try MediaTransferDelegate.check(response)
        // Some firmware only acknowledges the upload. The caller also checks the
        // refreshed file listing, including the final size, before reporting success.
        let result = try SharedJSON.decode(GLKVMResponse<GLKVMJSONObject>.self, from: data)
        guard result.ok else { throw MediaTransferError.rejected }
        if case .object(let image) = result.result["image"],
           case .int(let written) = image["written"], written != size { throw MediaTransferError.incomplete }
    }

    func downloadMedia(name: String, size: Int64, destination: URL,
                       progress: @escaping @Sendable (Int64) -> Void) async throws {
        let media = mediaSession()
        defer { media.invalidateAndCancel() }
        let request = try mediaRequest("api/msd/read", image: name, upload: false)
        let (temp, response) = try await MediaTransferDelegate(progress, maximum: size).download(request, in: media)
        defer { try? FileManager.default.removeItem(at: temp) }
        try MediaTransferDelegate.check(response)
        let received = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard let received, received == size else { throw MediaTransferError.incomplete }
        try Task.checkCancellation()
        // Never replace a local file, even if it appeared during the transfer.
        try FileManager.default.moveItem(at: temp, to: destination)
    }

    func msdWriteRemote(url: URL, image: String? = nil, prefix: String? = nil, insecure: Bool? = nil, timeout: Double? = nil, removeIncomplete: Bool? = nil) async throws -> [GLKVMMSDWriteResult] {
        var query: [URLQueryItem] = [URLQueryItem(name: "url", value: url.absoluteString)]
        if let image {
            query.append(URLQueryItem(name: "image", value: image))
        }
        if let prefix {
            query.append(URLQueryItem(name: "prefix", value: prefix))
        }
        if let insecure {
            query.append(URLQueryItem(name: "insecure", value: insecure ? "true" : "false"))
        }
        if let timeout {
            query.append(URLQueryItem(name: "timeout", value: String(timeout)))
        }
        if let removeIncomplete {
            query.append(URLQueryItem(name: "remove_incomplete", value: removeIncomplete ? "true" : "false"))
        }

        let data = try await requestData(
            method: "POST",
            path: "api/msd/write_remote",
            query: query,
            body: Data(),
            contentType: "application/x-www-form-urlencoded"
        )

        let text = String(decoding: data, as: UTF8.self)
        let lines = text.split(whereSeparator: \.isNewline)

        var results: [GLKVMMSDWriteResult] = []
        results.reserveCapacity(lines.count)

        for line in lines {
            let lineData = Data(line.utf8)
            if let wrapped = try? SharedJSON.decode(GLKVMResponse<GLKVMMSDWriteResult>.self, from: lineData) {
                results.append(wrapped.result)
                continue
            }
            if let unwrapped = try? SharedJSON.decode(GLKVMMSDWriteResult.self, from: lineData) {
                results.append(unwrapped)
                continue
            }
        }

        return results
    }

    func msdRemove(image: String) async throws {
        let response = try await request(
            method: "POST",
            path: "api/msd/remove",
            query: [URLQueryItem(name: "image", value: image)],
            body: Data(),
            contentType: "application/x-www-form-urlencoded",
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
        guard response.ok else { throw MediaTransferError.rejected }
    }

    func msdReset() async throws {
        _ = try await request(
            method: "POST",
            path: "api/msd/reset",
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
    }
}

extension GLKVMClient {
    func getAtxState() async throws -> ATXState {
        let response = try await request(
            method: "GET",
            path: "api/atx",
            cachePolicy: .reloadIgnoringLocalCacheData,
            responseType: GLKVMResponse<ATXState>.self
        )
        guard response.ok else { throw ATXError.rejected }
        return response.result
    }

    // The GL.iNet console sends a single click with the front-panel button name.
    func performATXAction(_ button: ATXButton) async throws {
        do {
            let response = try await request(
                method: "POST",
                path: "api/atx/click",
                query: [URLQueryItem(name: "button", value: button.rawValue)],
                responseType: GLKVMResponse<GLKVMEmptyResult>.self
            )
            guard response.ok else { throw ATXError.rejected }
        } catch ClientError.httpError(let code, _) {
            throw ATXError.httpStatus(code)
        }
    }
}

extension GLKVMClient {
    func resetStreamer() async throws {
        _ = try await request(
            method: "POST",
            path: "api/streamer/reset",
            responseType: GLKVMResponse<GLKVMEmptyResult>.self
        )
    }
}

extension GLKVMClient {
    func getGpioState() async throws -> GLKVMGpioState {
        let response = try await request(
            method: "GET",
            path: "api/gpio",
            cachePolicy: .reloadIgnoringLocalCacheData,
            responseType: GLKVMResponse<GLKVMGpioState>.self
        )
        return response.result
    }

    func setGpioSwitch(channel: String, state: Bool) async throws {
        try await postFormQuery(
            path: "api/gpio/switch",
            query: [
                URLQueryItem(name: "channel", value: channel),
                URLQueryItem(name: "state", value: state ? "true" : "false"),
            ]
        )
    }

    func pulseGpio(channel: String, delay: Double? = nil) async throws {
        var query = [URLQueryItem(name: "channel", value: channel)]
        if let delay {
            query.append(URLQueryItem(name: "delay", value: String(delay)))
        }
        try await postFormQuery(path: "api/gpio/pulse", query: query)
    }
}

extension GLKVMClient {
    /// `stream` tells kvmd whether this client watches the video. kvmd runs the video streamer
    /// only while at least one socket has it enabled.
    func makeWebSocketClient(stream: Bool = true, decodeEvents: Bool = false) throws -> WebSocketClient {
        var url = try websocketURL()
        url.append(queryItems: [URLQueryItem(name: "stream", value: stream ? "1" : "0")])

        var request = URLRequest(url: url)
        if let authToken, !authToken.isEmpty {
            request.setValue("auth_token=\(authToken)", forHTTPHeaderField: "Cookie")
        }

        return WebSocketClient(session: session, request: request, decodeEvents: decodeEvents)
    }

    actor WebSocketClient {
        enum WebSocketError: Error {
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
        nonisolated let events: AsyncStream<GLKVMWebSocketEvent>
        private let continuation: AsyncStream<GLKVMWebSocketEvent>.Continuation

        private let session: URLSession
        private let request: URLRequest
        private let decodeEvents: Bool
        private let encoder = JSONEncoder()

        private var task: URLSessionWebSocketTask?
        private var receiveTask: Task<Void, Never>?
        private var pingTask: Task<Void, Never>?
        private var lastActivityTime: ContinuousClock.Instant?

        init(session: URLSession, request: URLRequest, decodeEvents: Bool = false) {
            self.session = session
            self.request = request
            self.decodeEvents = decodeEvents

            let (events, continuation) = AsyncStream<GLKVMWebSocketEvent>.makeStream()
            self.events = events
            self.continuation = continuation
        }

        func connect() {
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

        func disconnect() {
            receiveTask?.cancel()
            receiveTask = nil

            pingTask?.cancel()
            pingTask = nil

            task?.cancel(with: .goingAway, reason: nil)
            task = nil
            lastActivityTime = nil

            continuation.finish()
        }

        func send(eventType: String, event: JSONValue = .object([:])) async throws {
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

        func sendHidKey(key: String, state: Bool, finish: Bool = false) async throws {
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

        func sendHidMouseButton(button: String, state: Bool) async throws {
            var payload = Data()
            payload.reserveCapacity(2 + button.utf8.count)
            payload.append(0x02)
            payload.append(state ? 0x01 : 0x00)
            payload.append(contentsOf: button.utf8)
            try await sendBinary(payload)
        }

        func sendHidMouseMove(toX: Int, toY: Int) async throws {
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

        func sendHidMouseRelative(deltaX: Int, deltaY: Int, squash: Bool = false) async throws {
            try await sendHidDelta(opcode: 0x04, deltaX: deltaX, deltaY: deltaY, squash: squash)
        }

        func sendHidMouseWheel(deltaX: Int, deltaY: Int, squash: Bool = false) async throws {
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

enum MediaTransferError: LocalizedError {
    case rejected, incomplete
    var errorDescription: String? {
        switch self {
        case .rejected: "The KVM declined the request. Refresh to check the drive."
        case .incomplete: "The file size could not be verified. Refresh before trying again."
        }
    }
}

final class MediaTransferDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let report: @Sendable (Int64) -> Void
    private let maximum: Int64?
    init(_ report: @escaping @Sendable (Int64) -> Void, maximum: Int64? = nil) {
        self.report = report
        self.maximum = maximum
    }

    static func check(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw MediaTransferError.rejected
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) { report(totalBytesSent) }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if let maximum, max(totalBytesExpectedToWrite, totalBytesWritten) > maximum {
            downloadTask.cancel()
            return
        }
        report(totalBytesWritten)
    }

    // The async URLSession.download convenience method skips download progress callbacks.
    // Use a dedicated task delegate and keep the temporary file before its callback returns.
    private var completion: CheckedContinuation<(URL, URLResponse), Error>?
    private var saved: Result<URL, Error>?

    func download(_ request: URLRequest, in session: URLSession) async throws -> (URL, URLResponse) {
        let task = session.downloadTask(with: request)
        let startLock = NSLock()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Cancellation can arrive before the delegate has been installed.
                startLock.withLock {
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    completion = continuation
                    task.delegate = self
                    task.resume()
                }
            }
        } onCancel: { startLock.withLock { task.cancel() } }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        saved = Result {
            let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: location, to: path)
            return path
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let continuation = completion else { return }
        completion = nil
        do {
            if let error { throw error }
            guard let saved, let response = task.response else { throw MediaTransferError.incomplete }
            continuation.resume(returning: (try saved.get(), response))
        } catch {
            if let file = try? saved?.get() { try? FileManager.default.removeItem(at: file) }
            continuation.resume(throwing: error)
        }
    }
}
