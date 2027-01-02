import Foundation
import Network
import Observation
import OverlookFoundation

@MainActor
@Observable
public final class KVMDeviceManager {
    public struct OpenRequest: Equatable, Sendable {
        public let id = UUID()
        public let device: KVMDevice
    }

    public struct DisconnectRequest: Equatable, Sendable {
        public let id = UUID()
        public let target: KVMDevice?
    }

    public var availableDevices: [KVMDevice] = []
    public var connectedDevice: KVMDevice?
    public private(set) var openRequest: OpenRequest?
    public private(set) var disconnectRequest: DisconnectRequest?
    private var connectionAttempt: UUID?
    public var isStartingConnection: Bool { connectionAttempt != nil }
    public private(set) var automaticConnectionAddress: String?
    public var glkvmClient: GLKVMClient?
    public var isScanning = false
    public var autoScanEnabled: Bool = false {
        didSet {
            guard autoScanEnabled != oldValue else { return }
            if autoScanEnabled {
                setupNetworkMonitoring()
            } else {
                stopNetworkMonitoring()
            }
        }
    }
    /// Credential keys (`host:port`) of devices with a password saved in the Keychain.
    public private(set) var savedPasswordDeviceKeys: Set<String> = []
    /// Credential keys (`host:port`) of devices with a remote OS login password saved in the Keychain.
    public private(set) var savedRemoteLoginPasswordDeviceKeys: Set<String> = []

    @ObservationIgnored var networkMonitor: NWPathMonitor?
    @ObservationIgnored var scanTask: Task<Void, Never>?
    @ObservationIgnored var deviceDiscoverySessions: [NWBrowser] = []

    // Discovery probes send no credentials, so they accept any certificate and pin nothing.
    @ObservationIgnored let probeSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        #if os(iOS)
        config.allowsCellularAccess = false
        #endif
        config.timeoutIntervalForRequest = 2
        config.timeoutIntervalForResource = 3
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config, delegate: DeviceTLSDelegate.unpinned(), delegateQueue: nil)
    }()

    private static let savedDevicesKey = "overlook.saved_devices.v1"
    private static let automaticConnectionKey = "overlook.connectOnLaunch.v1"
    @ObservationIgnored private var didCheckStartupConnection = false

    private struct PersistedDevice: Codable, Hashable {
        let host: String
        let port: Int
        let name: String
        let type: KVMDeviceType
        // Tokens are kept in the Keychain and written here as "". The field remains so older
        // builds can still read the list; it holds a token only until its Keychain write succeeds.
        var authToken: String
        let capabilities: Set<KVMCapability>
        // Optional so records saved before this setting existed still decode (as Automatic).
        var pasteKeymap: String?
        var customName: String?
    }

    @ObservationIgnored private let deviceDefaults: UserDefaults

    @ObservationIgnored private let credentials: any DeviceCredentialStoring
    /// Tests replace this to answer device requests in memory.
    @ObservationIgnored private let clientConfiguration: URLSessionConfiguration
    @ObservationIgnored private let syncsSystemIndex: Bool

    public init(
        deviceDefaults: UserDefaults,
        credentials: any DeviceCredentialStoring,
        clientConfiguration: URLSessionConfiguration = .default,
        syncsSystemIndex: Bool = false
    ) {
        self.deviceDefaults = deviceDefaults
        self.credentials = credentials
        self.clientConfiguration = clientConfiguration
        self.syncsSystemIndex = syncsSystemIndex
        loadPersistedDevices()
        if let address = deviceDefaults.string(forKey: Self.automaticConnectionKey), !address.isEmpty {
            automaticConnectionAddress = address
        }
        applySingleDeviceDefaultIfNeeded()
    }

    public convenience init() {
        let defaults = UserDefaults.standard
        #if os(iOS) || os(visionOS)
        let credentials = DeviceCredentialStore(installationDefaults: defaults)
        #else
        let credentials = DeviceCredentialStore()
        #endif
        self.init(deviceDefaults: defaults, credentials: credentials, syncsSystemIndex: true)
        if autoScanEnabled {
            setupNetworkMonitoring()
        }
        migratePlaintextTokens()
        syncSystemIndexIfNeeded()
        Task {
            await refreshSavedCredentialKeys()
        }
    }

    public func refreshSavedRemoteLoginPasswordKeys() async {
        savedRemoteLoginPasswordDeviceKeys = await credentials.accounts(of: .remoteLoginPassword)
    }

    private func refreshSavedCredentialKeys() async {
        savedPasswordDeviceKeys = await credentials.accounts(of: .password)
        await refreshSavedRemoteLoginPasswordKeys()
    }

    @discardableResult
    public func addManualDevice(host: String, port: Int, type: KVMDeviceType, authToken: String = "", customName: String? = nil) -> KVMDevice {
        let name = KVMDevice.normalizedName(customName)
        if authToken.isEmpty, let saved = availableDevices.first(where: { $0.id.hasPrefix("saved-") && $0.matches(host: host, port: port) }) {
            return name.map { renameDevice(saved, to: $0) } ?? saved
        }
        let device = hydratedDevice(KVMDevice(
            id: "manual-\(UUID().uuidString)",
            name: "Manual KVM @ \(host):\(port)",
            host: host,
            port: port,
            type: type,
            authToken: authToken,
            capabilities: [.videoStreaming, .keyboardInput, .mouseInput],
            customName: name
        ))

        availableDevices.append(device)
        return device
    }

    @discardableResult
    public func saveManualDevice(host: String, port: Int, customName: String? = nil) -> KVMDevice {
        let matches = availableDevices.filter { $0.matches(host: host, port: port) }
        let device = matches.first(where: { $0.id.hasPrefix("saved-") }) ?? matches.first
            ?? addManualDevice(host: host, port: port, type: .glinetComet)
        if let name = KVMDevice.normalizedName(customName) { return renameDevice(device, to: name) }
        return device.id.hasPrefix("saved-") ? device : persistDevice(device)
    }

    @discardableResult
    public func renameDevice(_ device: KVMDevice, to name: String) -> KVMDevice {
        let matches = availableDevices.filter { $0.matches(host: device.host, port: device.port) }
        let latest = matches.first(where: { $0.id.hasPrefix("saved-") }) ?? matches.first ?? device
        if latest.id.hasPrefix("saved-"), latest.customName == KVMDevice.normalizedName(name) { return latest }
        let saved = persistDevice(latest, renameTo: name)
        if connectedDevice?.matches(host: saved.host, port: saved.port) == true {
            connectedDevice?.customName = saved.customName
        }
        return saved
    }

    public func automaticallyConnects(to device: KVMDevice) -> Bool {
        automaticConnectionAddress == device.connectionString.lowercased()
    }

    public func setAutomaticConnection(to device: KVMDevice?) {
        guard let device else {
            rememberAutomaticConnection(nil)
            return
        }
        guard let current = availableDevices.first(where: { $0.matches(host: device.host, port: device.port) }) else { return }
        let saved = current.id.hasPrefix("saved-") ? current : persistDevice(current)
        rememberAutomaticConnection(saved)
    }

    private func rememberAutomaticConnection(_ device: KVMDevice?) {
        let address = device?.connectionString.lowercased()
        // An empty value is an explicit opt-out. A missing value belongs to a new or older installation.
        deviceDefaults.set(address ?? "", forKey: Self.automaticConnectionKey)
        automaticConnectionAddress = address
    }

    private func applySingleDeviceDefaultIfNeeded() {
        guard deviceDefaults.object(forKey: Self.automaticConnectionKey) == nil else { return }
        let saved = availableDevices.filter { $0.id.hasPrefix("saved-") }
        guard !saved.isEmpty else { return }
        rememberAutomaticConnection(saved.count == 1 ? saved[0] : nil)
    }

    public var savedDevices: [KVMDevice] {
        availableDevices.filter { $0.id.hasPrefix("saved-") }.sorted { $0.displayName < $1.displayName }
    }

    /// Resolves a machine query (from `overlook://` URLs or App Intents) against saved devices,
    /// then available devices: exact `host:port`, display name, host, or unique short hostname.
    public func device(matchingQuery query: String) -> KVMDevice? {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return nil }
        for pool in [savedDevices, availableDevices] {
            if let match = pool.first(where: { $0.connectionString.lowercased() == needle }) { return match }
            if let match = pool.first(where: { $0.displayName.lowercased() == needle }) { return match }
            if let match = pool.first(where: { $0.host.lowercased() == needle }) { return match }
            let shortMatches = pool.filter {
                $0.host.split(separator: ".", maxSplits: 1).first?.lowercased() == needle
            }
            if shortMatches.count == 1 { return shortMatches[0] }
        }
        return nil
    }

    public func requestOpen(_ device: KVMDevice) {
        didCheckStartupConnection = true
        disconnectRequest = nil
        openRequest = OpenRequest(device: device)
    }

    @discardableResult
    public func requestOpen(url: URL) -> Bool {
        guard let target = OverlookURL.target(from: url),
              let device = device(matchingQuery: target) else { return false }
        requestOpen(device)
        return true
    }

    public func takeOpenRequest() -> KVMDevice? {
        guard !isStartingConnection, let device = openRequest?.device else { return nil }
        openRequest = nil
        return device
    }

    public func requestDisconnect(_ device: KVMDevice? = nil) {
        didCheckStartupConnection = true
        if let pending = openRequest?.device,
           device.map({ pending.matches(host: $0.host, port: $0.port) }) ?? true {
            openRequest = nil
        }
        disconnectRequest = DisconnectRequest(target: device)
    }

    public func takeDisconnectRequest() -> DisconnectRequest? {
        guard let request = disconnectRequest else { return nil }
        disconnectRequest = nil
        return request
    }

    public func shouldDisconnect(for target: KVMDevice?) -> Bool {
        guard let connected = connectedDevice else { return false }
        guard let target else { return true }
        return connected.matches(host: target.host, port: target.port)
    }

    public func toggleSession(at address: String) {
        guard let device = savedDevices.first(where: { $0.connectionString.lowercased() == address }) else { return }
        if shouldDisconnect(for: device) {
            // A cold launch can already be opening this machine before the intent arrives.
            if !isStartingConnection { requestDisconnect(device) }
        } else {
            requestOpen(device)
        }
    }

    @discardableResult
    public func handleURL(_ url: URL) -> Bool {
        switch OverlookURL.action(from: url) {
        case .connect(let query):
            guard let device = device(matchingQuery: query) else { return false }
            requestOpen(device)
            return true
        case .disconnect(nil):
            requestDisconnect(nil)
            return true
        case .disconnect(let query?):
            guard let device = device(matchingQuery: query) else { return false }
            requestDisconnect(device)
            return true
        case nil:
            return false
        }
    }

    private func syncSystemIndexIfNeeded() {
        guard syncsSystemIndex else { return }
        KVMSpotlightIndex.sync(devices: savedDevices)
    }

    public func takeStartupDevice() -> KVMDevice? {
        guard !didCheckStartupConnection else { return nil }
        didCheckStartupConnection = true
        guard connectedDevice == nil else { return nil }
        return availableDevices.first { $0.id.hasPrefix("saved-") && automaticallyConnects(to: $0) }
    }

    /// Startup, window and menu-bar connections all acquire the same slot. A late
    /// completion must never clear the slot belonging to a newer connection.
    public func beginConnectionAttempt() -> UUID? {
        guard !isStartingConnection else { return nil }
        didCheckStartupConnection = true
        let attempt = UUID()
        connectionAttempt = attempt
        return attempt
    }

    public func isCurrentAttempt(_ attempt: UUID) -> Bool {
        !Task.isCancelled && connectionAttempt == attempt
    }

    private func checkAttempt(_ attempt: UUID) throws {
        guard isCurrentAttempt(attempt) else { throw CancellationError() }
    }

    public func endConnectionAttempt(_ attempt: UUID) {
        if connectionAttempt == attempt { connectionAttempt = nil }
    }

    /// The API session is already visible while the HID request is outstanding.
    /// Disconnect or a replacement client must prevent both video and audio startup.
    public func finishConnection(
        to device: KVMDevice,
        attempt: UUID,
        prepareInput: (GLKVMClient) -> Void,
        startStream: @MainActor () async throws -> Void
    ) async throws {
        guard isCurrentAttempt(attempt), connectedDevice?.id == device.id, let client = glkvmClient else { return }
        prepareInput(client)
        try? await client.setHidConnected(true)
        guard isCurrentAttempt(attempt), connectedDevice?.id == device.id, glkvmClient === client else { return }
        try await startStream()
    }

    public func removeDevice(_ device: KVMDevice) {
        availableDevices.removeAll { $0.id == device.id }

        if connectedDevice?.id == device.id {
            disconnectFromDevice()
        }
    }

    @discardableResult
    public func forgetDevice(_ device: KVMDevice) -> Task<Void, Never> {
        let host = device.host
        let port = device.port

        var current = readPersistedDevices()
        current.removeAll { $0.host == host && $0.port == port }
        if automaticallyConnects(to: device) { rememberAutomaticConnection(nil) }
        writePersistedDevices(current)
        deviceDefaults.removeObject(forKey: device.audioPreferenceKey)
        deviceDefaults.removeObject(forKey: RemoteKeyboardShortcuts.connectionKey(device.connectionString))
        deviceDefaults.removeObject(forKey: pasteKeymapPreferenceKey(host: host, port: port))
        deviceDefaults.removeObject(forKey: remoteLoginPressReturnKey(for: device))

        let key = credentialKey(host: host, port: port)
        let deletion = Task { [credentials] in
            await credentials.delete(.authToken, account: key)
            await credentials.delete(.password, account: key)
            await credentials.delete(.remoteLoginPassword, account: key)
        }
        savedPasswordDeviceKeys.remove(key)
        savedRemoteLoginPasswordDeviceKeys.remove(key)
        DeviceCertificatePins.removePin(host: host, port: port, from: deviceDefaults)

        availableDevices.removeAll { $0.host == host && $0.port == port }
        syncSystemIndexIfNeeded()
        if connectedDevice?.host == host, connectedDevice?.port == port {
            disconnectFromDevice()
        }
        return deletion
    }

    public func hasSavedPassword(for device: KVMDevice) -> Bool {
        savedPasswordDeviceKeys.contains(credentialKey(host: device.host, port: device.port))
    }

    /// The saved password, read off the main thread. Used only to prefill the password
    /// prompt; Overlook never signs in with it without the user confirming.
    public func savedPassword(for device: KVMDevice) async -> String? {
        guard hasSavedPassword(for: device) else { return nil }
        let key = credentialKey(host: device.host, port: device.port)
        return await credentials.read(.password, account: key)
    }

    public func forgetSavedPassword(for device: KVMDevice) {
        let key = credentialKey(host: device.host, port: device.port)
        savedPasswordDeviceKeys.remove(key)
        Task { [credentials] in
            await credentials.delete(.password, account: key)
        }
    }

    public func hasSavedRemoteLoginPassword(for device: KVMDevice) -> Bool {
        savedRemoteLoginPasswordDeviceKeys.contains(credentialKey(host: device.host, port: device.port))
    }

    /// The saved remote machine OS login password, read off the main thread.
    public func savedRemoteLoginPassword(for device: KVMDevice) async -> String? {
        guard hasSavedRemoteLoginPassword(for: device) else { return nil }
        let key = credentialKey(host: device.host, port: device.port)
        return await credentials.read(.remoteLoginPassword, account: key)
    }

    /// Saves the remote machine OS login password verbatim (whitespace preserved).
    /// Passing an empty password clears any saved password and returns `false`.
    @discardableResult
    public func saveRemoteLoginPassword(_ password: String, for device: KVMDevice) async -> Bool {
        if password.isEmpty {
            await forgetRemoteLoginPassword(for: device).value
            return false
        }
        let key = credentialKey(host: device.host, port: device.port)
        let saved = await credentials.save(password, as: .remoteLoginPassword, account: key)
        if saved {
            savedRemoteLoginPasswordDeviceKeys.insert(key)
        }
        return saved
    }

    @discardableResult
    public func forgetRemoteLoginPassword(for device: KVMDevice) -> Task<Void, Never> {
        let key = credentialKey(host: device.host, port: device.port)
        savedRemoteLoginPasswordDeviceKeys.remove(key)
        return Task { [credentials] in
            await credentials.delete(.remoteLoginPassword, account: key)
        }
    }

    public func remoteLoginPressReturn(for device: KVMDevice) -> Bool {
        deviceDefaults.bool(forKey: remoteLoginPressReturnKey(for: device))
    }

    public func setRemoteLoginPressReturn(_ pressReturn: Bool, for device: KVMDevice) {
        deviceDefaults.set(pressReturn, forKey: remoteLoginPressReturnKey(for: device))
    }

    /// `rememberPassword` applies only after a successful login with `password`:
    /// `true` saves it in the Keychain, `false` removes a saved one, `nil` changes nothing.
    /// `twoFactorCode` is not sent if the device has 2FA off, and is never saved.
    @discardableResult
    public func connectToDevice(
        _ device: KVMDevice,
        attempt: UUID,
        authToken: String? = nil,
        password: String? = nil,
        twoFactorCode: String? = nil,
        rememberPassword: Bool? = nil,
        user: String = "admin"
    ) async throws -> KVMDevice {
        try checkAttempt(attempt)
        let isValid = try await validateDeviceConnection(device)
        try checkAttempt(attempt)
        guard isValid else {
            throw KVMError.connectionFailed
        }

        // Update device auth token if provided
        var finalDevice: KVMDevice
        if let token = authToken {
            var updatedDevice = device
            updatedDevice.authToken = token

            // Update in available devices
            if let index = availableDevices.firstIndex(where: { $0.id == device.id }) {
                availableDevices[index].authToken = token
            }

            finalDevice = updatedDevice
        } else {
            finalDevice = device
            if finalDevice.authToken.isEmpty {
                let key = credentialKey(host: device.host, port: device.port)
                if let storedToken = await credentials.read(.authToken, account: key) {
                    finalDevice.authToken = storedToken
                }
            }
        }

        try checkAttempt(attempt)
        guard let client = try? GLKVMClient(device: finalDevice, allowInsecureTLS: true, configuration: clientConfiguration, defaults: deviceDefaults) else {
            throw KVMError.connectionFailed
        }

        do {
            try await client.authCheck()
        } catch let mismatch as DeviceCertificateMismatch {
            // Stopped during the TLS handshake: no token was sent, and no password must be.
            throw mismatch
        } catch {
            try checkAttempt(attempt)
            // nil if the device did not give a usable answer.
            let needsTwoFactorCode = try await client.isTwoFactorEnabled()
            try checkAttempt(attempt)
            if let password, !password.isEmpty {
                let code = needsTwoFactorCode == false ? "" : (twoFactorCode ?? "").filter { !$0.isWhitespace }
                if needsTwoFactorCode == true, code.isEmpty {
                    // The login would fail without the code, so the password is not sent.
                    throw KVMError.twoFactorCodeRequired
                }
                let token: String
                do {
                    token = try await client.authLogin(user: user, password: password, twoFactorCode: code)
                } catch GLKVMClient.ClientError.httpError(let statusCode, _) where statusCode < 500 {
                    try checkAttempt(attempt)
                    if needsTwoFactorCode != false {
                        // The device does not say which of the two was wrong, so a saved
                        // password is kept: a mistyped or expired code is more likely.
                        throw KVMError.twoFactorLoginRejected
                    }
                    await forgetSavedPassword(ifEqualTo: password, for: finalDevice)
                    throw KVMError.passwordRejected
                }
                try checkAttempt(attempt)
                client.authToken = token
                if let rememberPassword {
                    await updateSavedPassword(password, remember: rememberPassword, for: finalDevice)
                    try checkAttempt(attempt)
                }

                var updated = finalDevice
                updated.authToken = token
                if let index = availableDevices.firstIndex(where: { $0.id == updated.id }) {
                    availableDevices[index].authToken = token
                }
                finalDevice = updated
            } else {
                throw needsTwoFactorCode == true ? KVMError.twoFactorCodeRequired : KVMError.authenticationFailed
            }
        }

        try checkAttempt(attempt)
        // Trust on first use: pin the certificate of the first successful connection.
        if DeviceCertificatePins.pin(host: finalDevice.host, port: finalDevice.port, defaults: deviceDefaults) == nil,
           let fingerprint = client.serverCertificateFingerprint {
            DeviceCertificatePins.setPin(fingerprint, host: finalDevice.host, port: finalDevice.port, defaults: deviceDefaults)
        }

        let tokenInKeychain = await storeToken(of: finalDevice)
        try checkAttempt(attempt)
        let persisted = persistDevice(finalDevice, pendingToken: tokenInKeychain ? "" : finalDevice.authToken)
        connectedDevice = persisted
        glkvmClient = client
        return persisted
    }

    /// A saved password the device rejected is known to be wrong; remove it so it is not offered again.
    private func forgetSavedPassword(ifEqualTo password: String, for device: KVMDevice) async {
        guard let saved = await savedPassword(for: device), saved == password else { return }
        forgetSavedPassword(for: device)
    }

    private func updateSavedPassword(_ password: String, remember: Bool, for device: KVMDevice) async {
        let key = credentialKey(host: device.host, port: device.port)
        if remember {
            if await credentials.save(password, as: .password, account: key) {
                savedPasswordDeviceKeys.insert(key)
            }
        } else if savedPasswordDeviceKeys.contains(key) {
            savedPasswordDeviceKeys.remove(key)
            await credentials.delete(.password, account: key)
        }
    }

    /// Replaces the pin with the certificate the device presented in `mismatch`. Only that exact
    /// certificate is trusted; if the device presents yet another one, the warning appears again.
    public func trustNewCertificate(_ mismatch: DeviceCertificateMismatch) {
        DeviceCertificatePins.setPin(mismatch.presentedFingerprint, host: mismatch.host, port: mismatch.port, defaults: deviceDefaults)
    }

    /// Saves the device's token in the Keychain off the main thread, so a Keychain
    /// permission prompt never blocks the UI. Returns false if the write failed.
    private func storeToken(of device: KVMDevice) async -> Bool {
        let token = device.authToken
        guard !token.isEmpty else { return true }
        let key = credentialKey(host: device.host, port: device.port)
        return await credentials.save(token, as: .authToken, account: key)
    }

    private func persistDevice(_ device: KVMDevice, pendingToken: String? = nil, renameTo newName: String? = nil) -> KVMDevice {
        var current = readPersistedDevices()
        let recordIndex = current.firstIndex { $0.host == device.host && $0.port == device.port }
        let existingRecord = recordIndex.map { current[$0] }
        // A reconnect may finish with an older snapshot after a rename or a reset to the automatic name.
        let customName: String?
        if let newName {
            customName = KVMDevice.normalizedName(newName)
        } else if let existingRecord {
            customName = existingRecord.customName
        } else {
            customName = device.customName
        }
        let record = PersistedDevice(
            host: device.host,
            port: device.port,
            name: device.name,
            type: device.type,
            // If the Keychain write failed, keep the token here so it is not lost;
            // the migration at the next launch moves it.
            authToken: pendingToken ?? existingRecord?.authToken ?? "",
            capabilities: device.capabilities,
            pasteKeymap: device.pasteKeymap
                ?? existingRecord?.pasteKeymap
                ?? deviceDefaults.string(forKey: pasteKeymapPreferenceKey(host: device.host, port: device.port)),
            customName: customName
        )

        if let index = recordIndex {
            current[index] = record
        } else {
            current.append(record)
        }
        writePersistedDevices(current)

        var saved = device
        saved.id = savedDeviceId(host: device.host, port: device.port)
        saved.pasteKeymap = record.pasteKeymap
        saved.customName = record.customName

        let others = availableDevices.filter { !$0.matches(host: saved.host, port: saved.port) }
        availableDevices = removeDuplicates(from: others + [saved]).sorted { $0.displayName < $1.displayName }
        applySingleDeviceDefaultIfNeeded()
        if existingRecord == nil
            || existingRecord?.name != record.name
            || existingRecord?.customName != record.customName {
            syncSystemIndexIfNeeded()
        }
        return saved
    }

    private func loadPersistedDevices() {
        let records = readPersistedDevices()
        guard !records.isEmpty else { return }

        let devices: [KVMDevice] = records.map { record in
            KVMDevice(
                id: savedDeviceId(host: record.host, port: record.port),
                name: record.name,
                host: record.host,
                port: record.port,
                type: record.type,
                authToken: record.authToken,
                capabilities: record.capabilities,
                pasteKeymap: record.pasteKeymap
                    ?? deviceDefaults.string(forKey: pasteKeymapPreferenceKey(host: record.host, port: record.port)),
                customName: record.customName
            )
        }
        availableDevices = removeDuplicates(from: devices).sorted { $0.displayName < $1.displayName }
    }

    /// Earlier versions stored tokens in plain text in UserDefaults. Moves them to the Keychain
    /// off the main thread, then blanks each one whose Keychain write succeeded. A failed write
    /// leaves the token in place (and in memory) to be retried at the next launch.
    private func migratePlaintextTokens() {
        let pending = readPersistedDevices()
            .filter { !$0.authToken.isEmpty }
            .map { (key: credentialKey(host: $0.host, port: $0.port), token: $0.authToken) }
        guard !pending.isEmpty else { return }

        Task {
            var migrated: [(key: String, token: String)] = []
            for item in pending {
                if await credentials.save(item.token, as: .authToken, account: item.key) {
                    migrated.append(item)
                }
            }
            guard !migrated.isEmpty else { return }

            var current = readPersistedDevices()
            var changed = false
            for index in current.indices {
                let key = credentialKey(host: current[index].host, port: current[index].port)
                // Skip records whose token changed since the migration started.
                guard migrated.contains(where: { $0.key == key && $0.token == current[index].authToken }) else { continue }
                current[index].authToken = ""
                changed = true
            }
            if changed {
                writePersistedDevices(current)
            }
        }
    }

    /// Sets the remote layout override. `nil` matches the local keyboard.
    public func setPasteKeymap(_ keymap: String?, for device: KVMDevice) {
        let host = device.host
        let port = device.port
        let normalizedKeymap = (keymap?.isEmpty == false) ? keymap : nil
        let preferenceKey = pasteKeymapPreferenceKey(host: host, port: port)
        if let normalizedKeymap {
            deviceDefaults.set(normalizedKeymap, forKey: preferenceKey)
        } else {
            deviceDefaults.removeObject(forKey: preferenceKey)
        }

        var current = readPersistedDevices()
        if let index = current.firstIndex(where: { $0.host.caseInsensitiveCompare(host) == .orderedSame && $0.port == port }) {
            current[index].pasteKeymap = normalizedKeymap
            writePersistedDevices(current)
        }

        for index in availableDevices.indices where availableDevices[index].matches(host: host, port: port) {
            availableDevices[index].pasteKeymap = normalizedKeymap
        }
        if connectedDevice?.matches(host: host, port: port) == true {
            connectedDevice?.pasteKeymap = normalizedKeymap
        }
    }

    func hydratedDevice(_ device: KVMDevice) -> KVMDevice {
        guard device.pasteKeymap == nil else { return device }
        var copy = device
        copy.pasteKeymap = deviceDefaults.string(forKey: pasteKeymapPreferenceKey(host: device.host, port: device.port))
        return copy
    }

    private func pasteKeymapPreferenceKey(host: String, port: Int) -> String {
        "overlook.pasteKeymap.v1.\(host.lowercased()):\(port)"
    }

    private func remoteLoginPressReturnKey(for device: KVMDevice) -> String {
        "overlook.remoteLoginPressReturn.v1.\(device.connectionString.lowercased())"
    }

    private func credentialKey(host: String, port: Int) -> String {
        "\(host):\(port)"
    }

    private func savedDeviceId(host: String, port: Int) -> String {
        let safeHost = host.replacingOccurrences(of: ":", with: "_")
        return "saved-\(safeHost)-\(port)"
    }

    private func readPersistedDevices() -> [PersistedDevice] {
        guard let data = deviceDefaults.data(forKey: Self.savedDevicesKey) else { return [] }
        return (try? JSONDecoder().decode([PersistedDevice].self, from: data)) ?? []
    }

    private func writePersistedDevices(_ devices: [PersistedDevice]) {
        guard let data = try? JSONEncoder().encode(devices) else { return }
        deviceDefaults.set(data, forKey: Self.savedDevicesKey)
    }

    public func disconnectFromDevice() {
        connectionAttempt = nil
        didCheckStartupConnection = true
        connectedDevice = nil
        glkvmClient = nil
    }

    isolated deinit {
        stopNetworkMonitoring()
        cancelScan()
        deviceDiscoverySessions.forEach { $0.cancel() }
        deviceDiscoverySessions.removeAll()
    }
}
