import Foundation

public struct KVMDevice: Identifiable, Codable, Sendable {
    public var id: String
    public var name: String
    public let host: String
    public let port: Int
    public var type: KVMDeviceType
    public var authToken: String
    public let capabilities: Set<KVMCapability>
    /// Remote layout override for typing and pasting. Keep the original persisted field name.
    public var pasteKeymap: String?
    public var customName: String?
    public var displayName: String { customName ?? name }

    public init(
        id: String,
        name: String,
        host: String,
        port: Int,
        type: KVMDeviceType,
        authToken: String,
        capabilities: Set<KVMCapability>,
        pasteKeymap: String? = nil,
        customName: String? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.type = type
        self.authToken = authToken
        self.capabilities = capabilities
        self.pasteKeymap = pasteKeymap
        self.customName = customName
    }

    public static func normalizedName(_ text: String?) -> String? {
        guard let text else { return nil }
        let name = text.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    public func matches(host: String, port: Int) -> Bool {
        self.port == port && self.host.caseInsensitiveCompare(host) == .orderedSame
    }

    /// Resolve against the live list so the picker and its actions always use the
    /// same device. Discovery and saving can give the same endpoint a new ID.
    public static func selection(in devices: [KVMDevice], preferring choice: KVMDevice?) -> KVMDevice? {
        guard let choice else { return devices.first }
        return devices.first { $0.id == choice.id }
            ?? devices.first { $0.matches(host: choice.host, port: choice.port) }
            ?? devices.first
    }

    public var connectionString: String {
        return "\(host):\(port)"
    }

    public var audioPreferenceKey: String { "overlook.audio.connection.v1.\(connectionString.lowercased())" }

    public var httpScheme: String {
        GLKVMClient.defaultHTTPScheme(for: port)
    }

    public var webSocketScheme: String {
        GLKVMClient.defaultWebSocketScheme(for: port)
    }

    public var originURL: String {
        return "\(httpScheme)://\(host):\(port)"
    }

    public var webRTCURL: String {
        return "\(webSocketScheme)://\(host):\(port)/janus/ws"
    }
}

extension KVMDevice: Hashable {
    public static func == (lhs: KVMDevice, rhs: KVMDevice) -> Bool {
        lhs.id == rhs.id
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

public struct KVMAddress: Equatable, Sendable {
    public let host: String
    public let port: Int

    public init?(_ input: String, port portText: String) {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let field = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, address.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let defaultPort = Int(field.isEmpty ? "443" : field), (1...65535).contains(defaultPort) else { return nil }
        let url = address.contains("://") ? address : "https://\(address)"
        guard let parts = URLComponents(string: url),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/",
              let host = parts.host, !host.isEmpty else { return nil }
        let authority = url.dropFirst((parts.scheme?.count ?? 0) + 3).prefix { $0 != "/" }
        let suffix = authority.dropFirst(host.count)
        if suffix.isEmpty {
            port = defaultPort
        } else {
            guard suffix.first == ":", let value = Int(suffix.dropFirst()), (1...65535).contains(value) else { return nil }
            port = value
        }
        self.host = host.lowercased()
    }
}

public enum MicrophoneNoiseCancellationMode: String, CaseIterable, Codable, Sendable {
    case off
    case webrtcNS
    case voiceIsolation

    public var displayName: String {
        switch self {
        case .off:
            return "Off (Raw)"
        case .webrtcNS:
            return "WebRTC NS"
        case .voiceIsolation:
            return "Voice Isolation"
        }
    }

    public var usesSoundIsolation: Bool {
        self == .voiceIsolation
    }
}

public struct AudioFeatureFlags: Codable, Equatable, Sendable {
    public static let defaultsKey = "overlook.audio.featureFlags.v1"

    public var micNoiseCancellation: Bool
    public var codeVADActivityMonitor: Bool
    public var codeVADSilenceGate: Bool

    public init(
        micNoiseCancellation: Bool = true,
        codeVADActivityMonitor: Bool = false,
        codeVADSilenceGate: Bool = false
    ) {
        self.micNoiseCancellation = micNoiseCancellation
        self.codeVADActivityMonitor = codeVADActivityMonitor || codeVADSilenceGate
        self.codeVADSilenceGate = codeVADSilenceGate
    }

    private enum CodingKeys: String, CodingKey {
        case micNoiseCancellation
        case codeVADActivityMonitor
        case codeVADSilenceGate
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        micNoiseCancellation = (try? container.decodeIfPresent(Bool.self, forKey: .micNoiseCancellation)) ?? true
        let gate = (try? container.decodeIfPresent(Bool.self, forKey: .codeVADSilenceGate)) ?? false
        let monitor = (try? container.decodeIfPresent(Bool.self, forKey: .codeVADActivityMonitor)) ?? false
        codeVADSilenceGate = gate
        codeVADActivityMonitor = monitor || gate
    }

    public static func load(from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: defaultsKey),
              let flags = try? JSONDecoder().decode(Self.self, from: data) else {
            return Self()
        }
        return flags
    }

    public func save(in defaults: UserDefaults) {
        var normalized = self
        if normalized.codeVADSilenceGate {
            normalized.codeVADActivityMonitor = true
        }
        guard let data = try? JSONEncoder().encode(normalized) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }
}

public struct ConnectionAudioPreferences: Codable, Equatable, Sendable {
    public var playback = false
    public var microphone = false
    public var volume = 1.0
    public var preferredInputUID: String?
    public var noiseCancellationMode: MicrophoneNoiseCancellationMode = .off

    public init(
        playback: Bool = false,
        microphone: Bool = false,
        volume: Double = 1.0,
        preferredInputUID: String? = nil,
        noiseCancellationMode: MicrophoneNoiseCancellationMode = .off
    ) {
        self.playback = playback
        self.microphone = microphone
        self.volume = volume
        self.preferredInputUID = Self.normalizedInputUID(preferredInputUID)
        self.noiseCancellationMode = noiseCancellationMode
    }

    private enum CodingKeys: String, CodingKey {
        case playback
        case microphone
        case volume
        case preferredInputUID
        case noiseCancellationMode
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        playback = try container.decodeIfPresent(Bool.self, forKey: .playback) ?? false
        microphone = try container.decodeIfPresent(Bool.self, forKey: .microphone) ?? false
        volume = try container.decodeIfPresent(Double.self, forKey: .volume) ?? 1.0
        preferredInputUID = Self.normalizedInputUID(
            try container.decodeIfPresent(String.self, forKey: .preferredInputUID)
        )
        noiseCancellationMode = (try? container.decodeIfPresent(
            MicrophoneNoiseCancellationMode.self,
            forKey: .noiseCancellationMode
        )) ?? .off
    }

    public static func normalizedInputUID(_ uid: String?) -> String? {
        guard let uid, !uid.isEmpty else { return nil }
        return uid
    }

    public static func load(for device: KVMDevice, from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: device.audioPreferenceKey),
              var preferences = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        preferences.volume = min(1, max(0, preferences.volume))
        preferences.preferredInputUID = Self.normalizedInputUID(preferences.preferredInputUID)
        return preferences
    }

    public func save(for device: KVMDevice, in defaults: UserDefaults) {
        var normalized = self
        normalized.volume = min(1, max(0, normalized.volume))
        normalized.preferredInputUID = Self.normalizedInputUID(normalized.preferredInputUID)
        guard let data = try? JSONEncoder().encode(normalized) else { return }
        defaults.set(data, forKey: device.audioPreferenceKey)
    }
}

/// Before a KVM is selected, remember only the controls the user actually changed.
/// Both the settings UI and a connection started without a window use this same value.
public struct ConnectionAudioSettings {
    private let defaults: UserDefaults
    private var playback: Bool?
    private var microphone: Bool?
    private var volume: Double?
    private var preferredInputUID: String??
    private var noiseCancellationMode: MicrophoneNoiseCancellationMode?

    public init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    public var hasPendingChanges: Bool {
        playback != nil || microphone != nil || volume != nil || preferredInputUID != nil || noiseCancellationMode != nil
    }

    public func preferences(for device: KVMDevice?) -> ConnectionAudioPreferences {
        var value = device.map { ConnectionAudioPreferences.load(for: $0, from: defaults) } ?? .init()
        if let playback { value.playback = playback }
        if let microphone { value.microphone = microphone }
        if let volume { value.volume = volume }
        if let preferredInputUID {
            value.preferredInputUID = ConnectionAudioPreferences.normalizedInputUID(preferredInputUID)
        }
        if let noiseCancellationMode { value.noiseCancellationMode = noiseCancellationMode }
        return value
    }

    public mutating func update(
        for device: KVMDevice?,
        playback: Bool? = nil,
        microphone: Bool? = nil,
        volume: Double? = nil,
        preferredInputUID: String?? = nil,
        noiseCancellationMode: MicrophoneNoiseCancellationMode? = nil
    ) {
        if let playback { self.playback = playback }
        if let microphone { self.microphone = microphone }
        if let volume, volume.isFinite { self.volume = min(1, max(0, volume)) }
        if let preferredInputUID {
            self.preferredInputUID = .some(ConnectionAudioPreferences.normalizedInputUID(preferredInputUID))
        }
        if let noiseCancellationMode { self.noiseCancellationMode = noiseCancellationMode }
        if let device { select(device) }
    }

    public mutating func select(_ device: KVMDevice) {
        guard hasPendingChanges else { return }
        preferences(for: device).save(for: device, in: defaults)
        self = Self(defaults: defaults)
    }
}

public enum KVMDeviceType: String, Codable, CaseIterable, Sendable {
    case glinetComet = "glinet_comet"
    case generic = "generic"
    case tailscale = "tailscale"
    case custom = "custom"

    public var displayName: String {
        switch self {
        case .glinetComet:
            return "GL.iNet Comet"
        case .generic:
            return "Generic KVM"
        case .tailscale:
            return "Tailscale KVM"
        case .custom:
            return "Custom KVM"
        }
    }
}

public enum KVMCapability: String, Codable, CaseIterable, Sendable {
    case videoStreaming = "video_streaming"
    case keyboardInput = "keyboard_input"
    case mouseInput = "mouse_input"
    case virtualMedia = "virtual_media"
    case powerManagement = "power_management"
    case ocrSupport = "ocr_support"

    public var displayName: String {
        switch self {
        case .videoStreaming:
            return "Video Streaming"
        case .keyboardInput:
            return "Keyboard Input"
        case .mouseInput:
            return "Mouse Input"
        case .virtualMedia:
            return "Virtual Media"
        case .powerManagement:
            return "Power Management"
        case .ocrSupport:
            return "OCR Support"
        }
    }
}

public enum KVMError: Error, LocalizedError, Sendable {
    case deviceNotFound
    case connectionFailed
    case authenticationFailed
    case unsupportedCapability
    case networkUnavailable
    case passwordRejected
    /// The device has 2FA enabled and no code was given.
    case twoFactorCodeRequired
    /// The device refused the password or the code, and 2FA is on or could not be checked.
    case twoFactorLoginRejected

    public var errorDescription: String? {
        switch self {
        case .deviceNotFound:
            return "KVM device not found"
        case .connectionFailed:
            return "Failed to connect to KVM device"
        case .authenticationFailed:
            return "Authentication failed"
        case .unsupportedCapability:
            return "Device does not support this capability"
        case .networkUnavailable:
            return "Network is not available"
        case .passwordRejected:
            return "The password was not accepted"
        case .twoFactorCodeRequired:
            return "A 2FA code is required"
        case .twoFactorLoginRejected:
            return "The password or 2FA code was not accepted"
        }
    }

    /// Errors the user resolves by entering a password.
    public var promptsForPassword: Bool {
        self == .authenticationFailed || self == .passwordRejected || needsTwoFactorCode
    }

    /// The password prompt must also ask for a 2FA code.
    public var needsTwoFactorCode: Bool {
        self == .twoFactorCodeRequired || self == .twoFactorLoginRejected
    }

    /// Prompt text that names where the password is sent, so the user can check the address.
    public func passwordPromptMessage(for device: KVMDevice, prefilled: Bool) -> String {
        let target = device.displayName.contains(device.connectionString)
            ? device.connectionString
            : "\(device.displayName) (\(device.connectionString))"
        var message: String
        switch self {
        case .passwordRejected:
            message = "\(target) did not accept the password. Check it and try again."
        case .twoFactorLoginRejected:
            message = "\(target) did not accept the password or 2FA code. Check both and try again with a current code."
        case .twoFactorCodeRequired:
            message = prefilled
                ? "Enter the 2FA code to sign in to \(target) with the password saved in the Keychain."
                : "Enter the password and 2FA code for \(target)."
        default:
            message = prefilled
                ? "Sign in to \(target) with the password saved in the Keychain?"
                : "Enter the password for \(target)."
        }
        if device.httpScheme == "http" {
            message += " This connection is not encrypted."
        }
        return message
    }
}
