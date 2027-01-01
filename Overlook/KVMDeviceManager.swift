import Foundation
import Network
import Observation
import OSLog
import CryptoKit
import Security
import Synchronization

private let keychainLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "me.thebo.Overlook", category: "keychain")
private let tlsLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "me.thebo.Overlook", category: "tls")

@MainActor
@Observable
final class KVMDeviceManager {
    struct OpenRequest: Equatable {
        let id = UUID()
        let device: KVMDevice
    }

    struct DisconnectRequest: Equatable {
        let id = UUID()
        let target: KVMDevice?
    }

    var availableDevices: [KVMDevice] = []
    var connectedDevice: KVMDevice?
    private(set) var openRequest: OpenRequest?
    private(set) var disconnectRequest: DisconnectRequest?
    private var connectionAttempt: UUID?
    var isStartingConnection: Bool { connectionAttempt != nil }
    private(set) var automaticConnectionAddress: String?
    var glkvmClient: GLKVMClient?
    var isScanning = false
    var autoScanEnabled: Bool = false {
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
    private(set) var savedPasswordDeviceKeys: Set<String> = []
    /// Credential keys (`host:port`) of devices with a remote OS login password saved in the Keychain.
    private(set) var savedRemoteLoginPasswordDeviceKeys: Set<String> = []
    
    @ObservationIgnored private var networkMonitor: NWPathMonitor?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var deviceDiscoverySessions: [NWBrowser] = []

    // Discovery probes send no credentials, so they accept any certificate and pin nothing.
    @ObservationIgnored private let probeSession: URLSession = {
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

    init(deviceDefaults: UserDefaults, credentials: any DeviceCredentialStoring,
         clientConfiguration: URLSessionConfiguration = .default,
         syncsSystemIndex: Bool = false) {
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

    convenience init() {
        let defaults = UserDefaults.standard
        #if os(iOS)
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

    func refreshSavedRemoteLoginPasswordKeys() async {
        savedRemoteLoginPasswordDeviceKeys = await credentials.accounts(of: .remoteLoginPassword)
    }

    private func refreshSavedCredentialKeys() async {
        savedPasswordDeviceKeys = await credentials.accounts(of: .password)
        await refreshSavedRemoteLoginPasswordKeys()
    }
    
    private func setupNetworkMonitoring() {
        guard networkMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                if path.status == .satisfied, self?.autoScanEnabled == true {
                    self?.scanForDevices()
                }
            }
        }
        
        let queue = DispatchQueue(label: "com.overlook.network")
        monitor.start(queue: queue)
        networkMonitor = monitor
    }

    private func stopNetworkMonitoring() {
        networkMonitor?.cancel()
        networkMonitor = nil
    }

    func cancelScan() {
        scanTask?.cancel()
    }
    
    func scanForDevices() {
        guard !isScanning else { return }
        
        isScanning = true
        let pinnedDevices = availableDevices.filter { $0.id.hasPrefix("manual-") || $0.id.hasPrefix("saved-") }
        availableDevices = pinnedDevices
        
        // Start multiple discovery methods
        scanTask = Task {
            defer {
                isScanning = false
                scanTask = nil
            }
            await withTaskGroup(of: [KVMDevice].self) { group in
                // GL.iNet Comet discovery
                group.addTask {
                    await self.discoverGLiNetDevices()
                }
                
                // Generic KVM discovery
                group.addTask {
                    await self.discoverGenericKVMDevices()
                }
                
                // Network scan for known ports
                group.addTask {
                    await self.scanKnownPorts()
                }
                
                // Collect results
                var allDevices: [KVMDevice] = []
                for await devices in group {
                    guard !Task.isCancelled else { return }
                    allDevices.append(contentsOf: devices)

                    let uniqueDevices = self.removeDuplicates(from: allDevices).map { self.hydratedDevice($0) }
                    await MainActor.run {
                        let pinnedDevices = self.availableDevices.filter { $0.id.hasPrefix("manual-") || $0.id.hasPrefix("saved-") }
                        let combined = self.removeDuplicates(from: pinnedDevices + uniqueDevices)
                        self.availableDevices = combined.sorted { $0.displayName < $1.displayName }
                    }
                }

            }
        }
    }
    
    private func discoverBonjourDevices(
        serviceType: String,
        queueLabel: String,
        makeDevice: @escaping @Sendable (NWEndpoint) -> KVMDevice
    ) async -> [KVMDevice] {
        let collector = Mutex<[KVMDevice]>([])
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: serviceType, domain: nil), using: .tcp)
        deviceDiscoverySessions.append(browser)
        defer {
            browser.cancel()
            deviceDiscoverySessions.removeAll { $0 === browser }
        }
        browser.browseResultsChangedHandler = { results, _ in
            let discovered = results.map { makeDevice($0.endpoint) }
            collector.withLock { $0.append(contentsOf: discovered) }
        }
        browser.start(queue: DispatchQueue(label: queueLabel))
        try? await Task.sleep(for: .seconds(5), tolerance: .seconds(0.5))
        return collector.withLock { $0 }
    }

    private func discoverGLiNetDevices() async -> [KVMDevice] {
        await discoverBonjourDevices(serviceType: "_comet._tcp", queueLabel: "com.overlook.glinet") { endpoint in
            Self.createBonjourDevice(
                from: endpoint,
                idPrefix: "glinet",
                defaultName: "GL.iNet Comet",
                port: 443,
                type: .glinetComet,
                capabilities: [.videoStreaming, .keyboardInput, .mouseInput, .virtualMedia, .powerManagement]
            )
        }
    }

    private func discoverGenericKVMDevices() async -> [KVMDevice] {
        await discoverBonjourDevices(serviceType: "_kvm._tcp", queueLabel: "com.overlook.generic") { endpoint in
            Self.createBonjourDevice(
                from: endpoint,
                idPrefix: "generic",
                defaultName: "Generic KVM",
                port: 8080,
                type: .generic,
                capabilities: [.videoStreaming, .keyboardInput, .mouseInput]
            )
        }
    }

    nonisolated private static func createBonjourDevice(
        from endpoint: NWEndpoint,
        idPrefix: String,
        defaultName: String,
        port: Int,
        type: KVMDeviceType,
        capabilities: Set<KVMCapability>
    ) -> KVMDevice {
        var name = defaultName
        var host = ""

        if case .service(let serviceName, let serviceType, let domain, _) = endpoint {
            name = serviceName
            host = "\(serviceName).\(serviceType).\(domain)"
        }

        return KVMDevice(
            id: "\(idPrefix)-\(UUID().uuidString)",
            name: name,
            host: host,
            port: port,
            type: type,
            authToken: "",
            capabilities: capabilities
        )
    }
    
    private func scanKnownPorts() async -> [KVMDevice] {
        var devices: [KVMDevice] = []
        
        // Common KVM ports to scan
        let knownPorts = [443, 8443, 80, 8080]
        let localNetwork = getLocalNetworkRange()

        let maxConcurrent = 24
        var targets: [(host: String, port: Int)] = []
        targets.reserveCapacity(localNetwork.count * knownPorts.count)
        for host in localNetwork {
            for port in knownPorts {
                targets.append((host: host, port: port))
            }
        }
        
        await withTaskGroup(of: KVMDevice?.self) { group in
            var nextIndex = 0
            var inFlight = 0

            while nextIndex < targets.count || inFlight > 0 {
                guard !Task.isCancelled else { return }
                while inFlight < maxConcurrent && nextIndex < targets.count {
                    let target = targets[nextIndex]
                    nextIndex += 1
                    inFlight += 1
                    group.addTask {
                        await self.checkKVMService(host: target.host, port: target.port)
                    }
                }

                if let device = await group.next() {
                    inFlight -= 1
                    if let device {
                        devices.append(device)
                    }
                }
            }
        }
        
        return devices
    }
    
    private func getLocalNetworkRange() -> [String] {
        var prefixes: Set<String> = []
        var hosts: [String] = []

        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&ifaddr) == 0, let first = ifaddr {
            defer { freeifaddrs(ifaddr) }

            var ptr: UnsafeMutablePointer<ifaddrs>? = first
            while let p = ptr {
                defer { ptr = p.pointee.ifa_next }
                guard let addr = p.pointee.ifa_addr else { continue }
                if addr.pointee.sa_family != UInt8(AF_INET) { continue }

                let flags = Int32(p.pointee.ifa_flags)
                if (flags & IFF_LOOPBACK) != 0 { continue }
                #if os(iOS)
                guard String(cString: p.pointee.ifa_name).hasPrefix("en") else { continue }
                #endif

                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let result = getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostname,
                    socklen_t(hostname.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if result != 0 { continue }
                let length = hostname.firstIndex(of: 0) ?? hostname.count
                let ip = String(decoding: hostname.prefix(length).map { UInt8(bitPattern: $0) }, as: UTF8.self)

                let parts = ip.split(separator: ".")
                guard parts.count == 4 else { continue }

                // Only scan typical private IPv4 ranges.
                let p0 = Int(parts[0]) ?? 0
                let p1 = Int(parts[1]) ?? 0
                let isPrivate = (p0 == 10) || (p0 == 192 && p1 == 168) || (p0 == 172 && (16...31).contains(p1))
                guard isPrivate else { continue }

                // Pragmatic /24 scan based on the interface IP.
                prefixes.insert("\(parts[0]).\(parts[1]).\(parts[2])")
            }
        }

        #if os(macOS)
        if prefixes.isEmpty {
            prefixes = [
                "192.168.1",
                "192.168.0",
                "10.0.0",
            ]
        }
        #endif

        for prefix in prefixes {
            for i in 1...254 {
                hosts.append("\(prefix).\(i)")
            }
        }

        return hosts
    }
    
    private enum ProbeResult {
        case found
        case unreachable
        case miss
    }

    private static func isUnreachableError(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        switch nsError.code {
        case NSURLErrorCannotConnectToHost,
             NSURLErrorTimedOut,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorCannotFindHost:
            return true
        default:
            return false
        }
    }

    private func checkKVMService(host: String, port: Int) async -> KVMDevice? {
        switch await probeGLKVM(host: host, port: port) {
        case .found:
            return KVMDevice(
                id: "scanned-\(host)-\(port)",
                name: "GLKVM @ \(host):\(port)",
                host: host,
                port: port,
                type: .glinetComet,
                authToken: "",
                capabilities: [.videoStreaming, .keyboardInput, .mouseInput, .virtualMedia, .powerManagement]
            )
        case .unreachable:
            return nil
        case .miss:
            break
        }

        if await probeWebUIKeywords(host: host, port: port) {
            return KVMDevice(
                id: "scanned-\(host)-\(port)",
                name: "KVM @ \(host):\(port)",
                host: host,
                port: port,
                type: .generic,
                authToken: "",
                capabilities: [.videoStreaming, .keyboardInput, .mouseInput]
            )
        }

        return nil
    }

    private func probeGLKVM(host: String, port: Int) async -> ProbeResult {
        let preferredSchemes: [String] = (port == 443 || port == 8443) ? ["https", "http"] : ["http", "https"]

        let paths = [
            "api/auth/check",
            "api/init/is_inited",
        ]

        for scheme in preferredSchemes {
            for path in paths {
                guard let url = URL(string: "\(scheme)://\(host):\(port)/\(path)") else { continue }
                var request = URLRequest(url: url)
                request.httpMethod = "GET"
                request.timeoutInterval = 2

                do {
                    let (_, response) = try await probeSession.data(for: request)
                    guard let http = response as? HTTPURLResponse else { continue }

                    switch http.statusCode {
                    case 200, 401, 403, 301, 302, 307, 308:
                        return .found
                    default:
                        continue
                    }
                } catch {
                    if Self.isUnreachableError(error) {
                        return .unreachable
                    }
                    continue
                }
            }
        }

        return .miss
    }

    private func probeWebUIKeywords(host: String, port: Int) async -> Bool {
        let preferredSchemes: [String] = (port == 443 || port == 8443) ? ["https", "http"] : ["http", "https"]

        for scheme in preferredSchemes {
            guard let url = URL(string: "\(scheme)://\(host):\(port)/") else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 2

            do {
                let (bytes, response) = try await probeSession.bytes(for: request)
                defer { bytes.task.cancel() }
                guard let http = response as? HTTPURLResponse else { continue }
                guard (200...399).contains(http.statusCode) else { continue }
                var data = Data()
                data.reserveCapacity(4096)
                for try await byte in bytes {
                    data.append(byte)
                    if data.count >= 4096 { break }
                }
                let text = String(decoding: data, as: UTF8.self).lowercased()

                if text.contains("kvmd") || text.contains("glkvm") || text.contains("comet") || text.contains("kvm") {
                    return true
                }
            } catch {
                if Self.isUnreachableError(error) {
                    return false
                }
                continue
            }
        }

        return false
    }
    
    private func removeDuplicates(from devices: [KVMDevice]) -> [KVMDevice] {
        var uniqueDevices: [KVMDevice] = []
        var seenHosts: Set<String> = []
        
        for device in devices {
            let hostKey = device.connectionString.lowercased()
            if !seenHosts.contains(hostKey) {
                seenHosts.insert(hostKey)
                uniqueDevices.append(device)
            }
        }
        
        return uniqueDevices
    }
    
    @discardableResult
    func addManualDevice(host: String, port: Int, type: KVMDeviceType, authToken: String = "", customName: String? = nil) -> KVMDevice {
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
    func saveManualDevice(host: String, port: Int, customName: String? = nil) -> KVMDevice {
        let matches = availableDevices.filter { $0.matches(host: host, port: port) }
        let device = matches.first(where: { $0.id.hasPrefix("saved-") }) ?? matches.first
            ?? addManualDevice(host: host, port: port, type: .glinetComet)
        if let name = KVMDevice.normalizedName(customName) { return renameDevice(device, to: name) }
        return device.id.hasPrefix("saved-") ? device : persistDevice(device)
    }

    @discardableResult
    func renameDevice(_ device: KVMDevice, to name: String) -> KVMDevice {
        let matches = availableDevices.filter { $0.matches(host: device.host, port: device.port) }
        let latest = matches.first(where: { $0.id.hasPrefix("saved-") }) ?? matches.first ?? device
        if latest.id.hasPrefix("saved-"), latest.customName == KVMDevice.normalizedName(name) { return latest }
        let saved = persistDevice(latest, renameTo: name)
        if connectedDevice?.matches(host: saved.host, port: saved.port) == true {
            connectedDevice?.customName = saved.customName
        }
        return saved
    }

    func automaticallyConnects(to device: KVMDevice) -> Bool {
        automaticConnectionAddress == device.connectionString.lowercased()
    }

    func setAutomaticConnection(to device: KVMDevice?) {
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

    var savedDevices: [KVMDevice] {
        availableDevices.filter { $0.id.hasPrefix("saved-") }.sorted { $0.displayName < $1.displayName }
    }

    /// Resolves a machine query (from `overlook://` URLs or App Intents) against saved devices,
    /// then available devices: exact `host:port`, display name, host, or unique short hostname.
    func device(matchingQuery query: String) -> KVMDevice? {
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

    func requestOpen(_ device: KVMDevice) {
        didCheckStartupConnection = true
        openRequest = OpenRequest(device: device)
    }

    @discardableResult
    func requestOpen(url: URL) -> Bool {
        guard let target = OverlookURL.target(from: url),
              let device = device(matchingQuery: target) else { return false }
        requestOpen(device)
        return true
    }

    func takeOpenRequest() -> KVMDevice? {
        guard !isStartingConnection, let device = openRequest?.device else { return nil }
        openRequest = nil
        return device
    }

    func requestDisconnect(_ device: KVMDevice? = nil) {
        if let pending = openRequest?.device,
           device.map({ pending.matches(host: $0.host, port: $0.port) }) ?? true {
            openRequest = nil
        }
        disconnectRequest = DisconnectRequest(target: device)
    }

    func takeDisconnectRequest() -> DisconnectRequest? {
        guard let request = disconnectRequest else { return nil }
        disconnectRequest = nil
        return request
    }

    func shouldDisconnect(for target: KVMDevice?) -> Bool {
        guard let connected = connectedDevice else { return false }
        guard let target else { return true }
        return connected.matches(host: target.host, port: target.port)
    }

    @discardableResult
    func handleURL(_ url: URL) -> Bool {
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

    func takeStartupDevice() -> KVMDevice? {
        guard !didCheckStartupConnection else { return nil }
        didCheckStartupConnection = true
        guard connectedDevice == nil else { return nil }
        return availableDevices.first { $0.id.hasPrefix("saved-") && automaticallyConnects(to: $0) }
    }

    /// Startup, window and menu-bar connections all acquire the same slot. A late
    /// completion must never clear the slot belonging to a newer connection.
    func beginConnectionAttempt() -> UUID? {
        guard !isStartingConnection else { return nil }
        didCheckStartupConnection = true
        let attempt = UUID()
        connectionAttempt = attempt
        return attempt
    }

    func isCurrentAttempt(_ attempt: UUID) -> Bool {
        !Task.isCancelled && connectionAttempt == attempt
    }

    private func checkAttempt(_ attempt: UUID) throws {
        guard isCurrentAttempt(attempt) else { throw CancellationError() }
    }

    func endConnectionAttempt(_ attempt: UUID) {
        if connectionAttempt == attempt { connectionAttempt = nil }
    }

    /// The API session is already visible while the HID request is outstanding.
    /// Disconnect or a replacement client must prevent both video and audio startup.
    func finishConnection(to device: KVMDevice, attempt: UUID,
                          prepareInput: (GLKVMClient) -> Void,
                          startStream: @MainActor () async throws -> Void) async throws {
        guard isCurrentAttempt(attempt), connectedDevice?.id == device.id, let client = glkvmClient else { return }
        prepareInput(client)
        try? await client.setHidConnected(true)
        guard isCurrentAttempt(attempt), connectedDevice?.id == device.id, glkvmClient === client else { return }
        try await startStream()
    }

    func removeDevice(_ device: KVMDevice) {
        availableDevices.removeAll { $0.id == device.id }
        
        if connectedDevice?.id == device.id {
            disconnectFromDevice()
        }
    }

    @discardableResult
    func forgetDevice(_ device: KVMDevice) -> Task<Void, Never> {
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
    
    func hasSavedPassword(for device: KVMDevice) -> Bool {
        savedPasswordDeviceKeys.contains(credentialKey(host: device.host, port: device.port))
    }

    /// The saved password, read off the main thread. Used only to prefill the password
    /// prompt; Overlook never signs in with it without the user confirming.
    func savedPassword(for device: KVMDevice) async -> String? {
        guard hasSavedPassword(for: device) else { return nil }
        let key = credentialKey(host: device.host, port: device.port)
        return await credentials.read(.password, account: key)
    }

    func forgetSavedPassword(for device: KVMDevice) {
        let key = credentialKey(host: device.host, port: device.port)
        savedPasswordDeviceKeys.remove(key)
        Task { [credentials] in
            await credentials.delete(.password, account: key)
        }
    }

    func hasSavedRemoteLoginPassword(for device: KVMDevice) -> Bool {
        savedRemoteLoginPasswordDeviceKeys.contains(credentialKey(host: device.host, port: device.port))
    }

    /// The saved remote machine OS login password, read off the main thread.
    func savedRemoteLoginPassword(for device: KVMDevice) async -> String? {
        guard hasSavedRemoteLoginPassword(for: device) else { return nil }
        let key = credentialKey(host: device.host, port: device.port)
        return await credentials.read(.remoteLoginPassword, account: key)
    }

    /// Saves the remote machine OS login password verbatim (whitespace preserved).
    /// Passing an empty password clears any saved password and returns `false`.
    @discardableResult
    func saveRemoteLoginPassword(_ password: String, for device: KVMDevice) async -> Bool {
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
    func forgetRemoteLoginPassword(for device: KVMDevice) -> Task<Void, Never> {
        let key = credentialKey(host: device.host, port: device.port)
        savedRemoteLoginPasswordDeviceKeys.remove(key)
        return Task { [credentials] in
            await credentials.delete(.remoteLoginPassword, account: key)
        }
    }

    func remoteLoginPressReturn(for device: KVMDevice) -> Bool {
        deviceDefaults.bool(forKey: remoteLoginPressReturnKey(for: device))
    }

    func setRemoteLoginPressReturn(_ pressReturn: Bool, for device: KVMDevice) {
        deviceDefaults.set(pressReturn, forKey: remoteLoginPressReturnKey(for: device))
    }

    /// `rememberPassword` applies only after a successful login with `password`:
    /// `true` saves it in the Keychain, `false` removes a saved one, `nil` changes nothing.
    /// `twoFactorCode` is not sent if the device has 2FA off, and is never saved.
    @discardableResult
    func connectToDevice(_ device: KVMDevice, attempt: UUID, authToken: String? = nil, password: String? = nil,
                         twoFactorCode: String? = nil, rememberPassword: Bool? = nil,
                         user: String = "admin") async throws -> KVMDevice {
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
    func trustNewCertificate(_ mismatch: DeviceCertificateMismatch) {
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

    /// Sets the keyboard layout used to type pasted text on the remote computer.
    /// `nil` means Automatic: the keymap configured on the device itself.
    func setPasteKeymap(_ keymap: String?, for device: KVMDevice) {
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

    private func hydratedDevice(_ device: KVMDevice) -> KVMDevice {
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
    
    private func validateDeviceConnection(_ device: KVMDevice) async throws -> Bool {
        guard let port = NWEndpoint.Port(rawValue: UInt16(device.port)) else {
            return false
        }

        let queue = DispatchQueue(label: "com.overlook.validate")
        let connection = NWConnection(host: NWEndpoint.Host(device.host), port: port, using: .tcp)
        let state = Mutex<(finished: Bool, timeout: Task<Void, Never>?)>((false, nil))

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                @Sendable func finish(_ result: Bool) {
                    let timeout: Task<Void, Never>? = state.withLock { current in
                        if current.finished { return nil }
                        current.finished = true
                        let pending = current.timeout
                        current.timeout = nil
                        return pending
                    }
                    timeout?.cancel()
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                    continuation.resume(returning: result)
                }

                let timeout = Task {
                    try? await Task.sleep(for: .seconds(5), tolerance: .seconds(0.5))
                    guard !Task.isCancelled else { return }
                    finish(false)
                }
                let alreadyFinished = state.withLock { current -> Bool in
                    if current.finished { return true }
                    current.timeout = timeout
                    return false
                }
                if alreadyFinished {
                    timeout.cancel()
                    return
                }

                connection.stateUpdateHandler = { connState in
                    switch connState {
                    case .ready:
                        finish(true)
                    case .failed, .cancelled:
                        finish(false)
                    default:
                        break
                    }
                }

                connection.start(queue: queue)
            }
        } onCancel: {
            let timeout = state.withLock { current -> Task<Void, Never>? in
                let pending = current.timeout
                current.timeout = nil
                return pending
            }
            timeout?.cancel()
            connection.cancel()
        }
    }
    
    func disconnectFromDevice() {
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

// MARK: - KVM Device Model
struct KVMDevice: Identifiable, Codable, Sendable {
    var id: String
    var name: String
    let host: String
    let port: Int
    var type: KVMDeviceType
    var authToken: String
    let capabilities: Set<KVMCapability>
    /// Keyboard layout (kvmd keymap name) used to type pasted text; `nil` uses the device's keymap.
    var pasteKeymap: String? = nil
    var customName: String? = nil
    var displayName: String { customName ?? name }

    static func normalizedName(_ text: String?) -> String? {
        guard let text else { return nil }
        let name = text.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    func matches(host: String, port: Int) -> Bool {
        self.port == port && self.host.caseInsensitiveCompare(host) == .orderedSame
    }

    /// Resolve against the live list so the picker and its actions always use the
    /// same device. Discovery and saving can give the same endpoint a new ID.
    static func selection(in devices: [KVMDevice], preferring choice: KVMDevice?) -> KVMDevice? {
        guard let choice else { return devices.first }
        return devices.first { $0.id == choice.id }
            ?? devices.first { $0.matches(host: choice.host, port: choice.port) }
            ?? devices.first
    }
    
    var connectionString: String {
        return "\(host):\(port)"
    }

    var audioPreferenceKey: String { "overlook.audio.connection.v1.\(connectionString.lowercased())" }

    var httpScheme: String {
        GLKVMClient.defaultHTTPScheme(for: port)
    }

    var webSocketScheme: String {
        GLKVMClient.defaultWebSocketScheme(for: port)
    }

    var originURL: String {
        return "\(httpScheme)://\(host):\(port)"
    }
    
    var webRTCURL: String {
        return "\(webSocketScheme)://\(host):\(port)/janus/ws"
    }
}

extension KVMDevice: Hashable {
    static func == (lhs: KVMDevice, rhs: KVMDevice) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

struct ConnectionAudioPreferences: Codable, Equatable {
    var playback = false
    var microphone = false
    var volume = 1.0

    static func load(for device: KVMDevice, from defaults: UserDefaults) -> Self {
        guard let data = defaults.data(forKey: device.audioPreferenceKey),
              var preferences = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        preferences.volume = min(1, max(0, preferences.volume))
        return preferences
    }

    func save(for device: KVMDevice, in defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: device.audioPreferenceKey)
    }
}

/// Before a KVM is selected, remember only the controls the user actually changed.
/// Both the settings UI and a connection started without a window use this same value.
struct ConnectionAudioSettings {
    private let defaults: UserDefaults
    private var playback: Bool?
    private var microphone: Bool?
    private var volume: Double?

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    var hasPendingChanges: Bool { playback != nil || microphone != nil || volume != nil }

    func preferences(for device: KVMDevice?) -> ConnectionAudioPreferences {
        var value = device.map { ConnectionAudioPreferences.load(for: $0, from: defaults) } ?? .init()
        if let playback { value.playback = playback }
        if let microphone { value.microphone = microphone }
        if let volume { value.volume = volume }
        return value
    }

    mutating func update(for device: KVMDevice?, playback: Bool? = nil, microphone: Bool? = nil, volume: Double? = nil) {
        if let playback { self.playback = playback }
        if let microphone { self.microphone = microphone }
        if let volume, volume.isFinite { self.volume = min(1, max(0, volume)) }
        if let device { select(device) }
    }

    mutating func select(_ device: KVMDevice) {
        guard hasPendingChanges else { return }
        preferences(for: device).save(for: device, in: defaults)
        self = Self(defaults: defaults)
    }
}

enum KVMDeviceType: String, Codable, CaseIterable, Sendable {
    case glinetComet = "glinet_comet"
    case generic = "generic"
    case tailscale = "tailscale"
    case custom = "custom"
    
    var displayName: String {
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

enum KVMCapability: String, Codable, CaseIterable, Sendable {
    case videoStreaming = "video_streaming"
    case keyboardInput = "keyboard_input"
    case mouseInput = "mouse_input"
    case virtualMedia = "virtual_media"
    case powerManagement = "power_management"
    case ocrSupport = "ocr_support"
    
    var displayName: String {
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

enum KVMError: Error, LocalizedError {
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
    
    var errorDescription: String? {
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
    var promptsForPassword: Bool {
        self == .authenticationFailed || self == .passwordRejected || needsTwoFactorCode
    }

    /// The password prompt must also ask for a 2FA code.
    var needsTwoFactorCode: Bool {
        self == .twoFactorCodeRequired || self == .twoFactorLoginRejected
    }

    /// Prompt text that names where the password is sent, so the user can check the address.
    func passwordPromptMessage(for device: KVMDevice, prefilled: Bool) -> String {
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

// MARK: - Keychain

protocol DeviceCredentialStoring: Sendable {
    typealias Kind = DeviceCredentialStore.Kind
    func read(_ kind: Kind, account: String) async -> String?
    func save(_ value: String, as kind: Kind, account: String) async -> Bool
    func delete(_ kind: Kind, account: String) async
    func accounts(of kind: Kind) async -> Set<String>
}

/// Stores device credentials as generic-password items in the Keychain, with a service
/// per credential kind (scoped to the installation on iOS) and account `host:port`.
/// Items are never synchronized through iCloud and are only readable after the first
/// unlock on this device. This actor keeps blocking Keychain calls off the main actor.
actor DeviceCredentialStore: DeviceCredentialStoring {
    enum Kind: String, Sendable {
        case authToken = "auth-token"
        case password
        case remoteLoginPassword = "remote-login-password"

        func label(for account: String) -> String {
            switch self {
            case .authToken:
                return "Overlook session for \(account)"
            case .password:
                return "Overlook password for \(account)"
            case .remoteLoginPassword:
                return "Overlook remote login password for \(account)"
            }
        }
    }

    private static let bundleID = Bundle.main.bundleIdentifier ?? "me.thebo.Overlook"
    private let servicePrefix: String

    #if os(macOS)
    /// The data protection keychain needs a keychain access group (provisioning profile).
    /// Builds without one get errSecMissingEntitlement and use the login keychain instead.
    private let keychains = [true, false]

    init() {
        servicePrefix = Self.bundleID
    }
    #else
    private let keychains = [true]
    #endif

    @MainActor init(installationDefaults: UserDefaults) {
        // iOS Keychain items can outlive app deletion; the ID must disappear with the pins.
        let key = "overlook.credentialInstallationID.v1"
        let installationID: UUID
        if let stored = installationDefaults.string(forKey: key), let id = UUID(uuidString: stored) {
            installationID = id
        } else {
            installationID = UUID()
            installationDefaults.set(installationID.uuidString, forKey: key)
        }
        servicePrefix = "\(Self.bundleID).\(installationID.uuidString)"
    }

    nonisolated func baseQuery(_ kind: Kind, account: String?, dataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "\(servicePrefix).\(kind.rawValue)",
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        if let account {
            query[kSecAttrAccount as String] = account
        }
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    func read(_ kind: Kind, account: String) -> String? {
        for dataProtection in keychains {
            var query = baseQuery(kind, account: account, dataProtection: dataProtection)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne

            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8) {
                return value
            }
            if status != errSecItemNotFound, status != errSecMissingEntitlement {
                log("read", kind, status)
            }
        }
        return nil
    }

    func save(_ value: String, as kind: Kind, account: String) -> Bool {
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        for dataProtection in keychains {
            let status = SecItemUpdate(baseQuery(kind, account: account, dataProtection: dataProtection) as CFDictionary, attributes as CFDictionary)
            if status == errSecSuccess {
                return true
            }
            if status != errSecItemNotFound, status != errSecMissingEntitlement {
                log("update", kind, status)
            }
        }

        for dataProtection in keychains {
            var item = baseQuery(kind, account: account, dataProtection: dataProtection)
            item.merge(attributes) { _, new in new }
            item[kSecAttrLabel as String] = kind.label(for: account)

            let status = SecItemAdd(item as CFDictionary, nil)
            if status == errSecSuccess {
                return true
            }
            if status != errSecMissingEntitlement {
                log("add", kind, status)
                return false
            }
        }
        return false
    }

    func delete(_ kind: Kind, account: String) {
        for dataProtection in keychains {
            let status = SecItemDelete(baseQuery(kind, account: account, dataProtection: dataProtection) as CFDictionary)
            if status != errSecSuccess, status != errSecItemNotFound, status != errSecMissingEntitlement {
                log("delete", kind, status)
            }
        }
    }

    /// Accounts that have an item of this kind. Reads attributes only, never secrets.
    func accounts(of kind: Kind) -> Set<String> {
        var accounts: Set<String> = []
        for dataProtection in keychains {
            var query = baseQuery(kind, account: nil, dataProtection: dataProtection)
            query[kSecReturnAttributes as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitAll

            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecSuccess, let items = result as? [[String: Any]] {
                for item in items {
                    if let account = item[kSecAttrAccount as String] as? String {
                        accounts.insert(account)
                    }
                }
            } else if status != errSecItemNotFound, status != errSecMissingEntitlement {
                log("list", kind, status)
            }
        }
        return accounts
    }

    private func log(_ operation: String, _ kind: Kind, _ status: OSStatus) {
        keychainLogger.error("\(kind.rawValue, privacy: .public) \(operation, privacy: .public) failed: \(status)")
    }
}

// MARK: - Certificate pinning

/// SHA-256 fingerprints of device certificates, pinned on first use per `host:port`.
/// GLKVM devices serve self-signed certificates that the system cannot verify, so the
/// fingerprint seen on the first successful connection is saved and every later TLS
/// connection to that address must present the same certificate. Fingerprints are not
/// secret, so they live in UserDefaults next to the saved device list.
enum DeviceCertificatePins {
    private static let defaultsKey = "overlook.certificate_pins.v1"

    private static func key(host: String, port: Int) -> String {
        "\(host.lowercased()):\(port)"
    }

    /// True if both addresses share one pin: same port, host names compared ignoring case.
    static func sameAddress(host: String, port: Int, as otherHost: String, port otherPort: Int) -> Bool {
        key(host: host, port: port) == key(host: otherHost, port: otherPort)
    }

    private static func readAll(from defaults: UserDefaults) -> [String: String] {
        defaults.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
    }

    static func pin(host: String, port: Int, defaults: UserDefaults = .standard) -> String? {
        readAll(from: defaults)[key(host: host, port: port)]
    }

    static func setPin(_ fingerprint: String, host: String, port: Int, defaults: UserDefaults = .standard) {
        var pins = readAll(from: defaults)
        pins[key(host: host, port: port)] = fingerprint
        defaults.set(pins, forKey: defaultsKey)
    }

    static func removePin(host: String, port: Int, from defaults: UserDefaults) {
        var pins = defaults.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
        guard pins.removeValue(forKey: key(host: host, port: port)) != nil else { return }
        defaults.set(pins, forKey: defaultsKey)
    }

    /// SHA-256 of the leaf certificate's DER encoding, as uppercase hex pairs separated by
    /// colons (the format of `openssl x509 -noout -fingerprint -sha256`).
    static func leafFingerprint(of trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            return nil
        }
        let der = SecCertificateCopyData(leaf) as Data
        return SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// The first and last four bytes, for comparing fingerprints at a glance.
    static func shortForm(_ fingerprint: String) -> String {
        let bytes = fingerprint.split(separator: ":")
        guard bytes.count > 8 else { return fingerprint }
        return bytes.prefix(4).joined(separator: ":") + "…" + bytes.suffix(4).joined(separator: ":")
    }
}

/// A device presented a different certificate than the one pinned for its address.
/// The connection was stopped during the TLS handshake, before any request, token or
/// password was sent.
struct DeviceCertificateMismatch: Error, CustomStringConvertible {
    let host: String
    let port: Int
    let pinnedFingerprint: String
    let presentedFingerprint: String

    var hostPort: String {
        "\(host):\(port)"
    }

    /// True if `device` is reached at the address whose pin did not match, compared the way
    /// pins are looked up (host names ignoring case).
    func concerns(_ device: KVMDevice) -> Bool {
        DeviceCertificatePins.sameAddress(host: host, port: port, as: device.host, port: device.port)
    }

    /// The warning shown in the main window and from the menu bar.
    var warningMessage: String {
        """
        \(hostPort) presented a different certificate than the one Overlook saved for it. Overlook stopped the connection and sent nothing.

        Saved: \(DeviceCertificatePins.shortForm(pinnedFingerprint))
        Now: \(DeviceCertificatePins.shortForm(presentedFingerprint))

        This is expected after a firmware update, a reset or a regenerated certificate. Otherwise, another device may be answering at this address. Trust the new certificate only if you know why it changed.
        """
    }

    var description: String {
        "The certificate of \(hostPort) has changed (saved \(DeviceCertificatePins.shortForm(pinnedFingerprint)), now \(DeviceCertificatePins.shortForm(presentedFingerprint))). The connection was stopped and nothing was sent."
    }
}

/// The one place where Overlook evaluates TLS server trust for device connections:
/// the HTTP API and login, the `/api/ws` WebSocket (all through `GLKVMClient`),
/// Janus signaling (`WebRTCManager`) and the discovery probe.
///
/// With an endpoint, certificates trusted by the system CA store (e.g. Tailscale Serve
/// or a trusted local CA) are accepted without pinning so renewals never trigger false
/// mismatch alerts. Otherwise, the device's self-signed certificate is accepted only if
/// its fingerprint matches the pin for `host:port`. Without a pin yet, the first
/// certificate this session sees is accepted and kept in `observedFingerprint`, so the
/// caller can pin it once the connection succeeds; later connections in the same session
/// must match it. A mismatch cancels the handshake and is kept in `mismatch`.
///
/// Without an endpoint (discovery probes, which send no credentials), any certificate is
/// accepted and nothing is pinned.
final class DeviceTLSDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let endpoint: (host: String, port: Int)?
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var _observedFingerprint: String?
    private var _mismatch: DeviceCertificateMismatch?

    convenience init(host: String, port: Int, defaults: UserDefaults = .standard) {
        self.init(endpoint: (host, port), defaults: defaults)
    }

    /// Accepts any certificate without pinning. Only for requests that carry no credentials.
    static func unpinned() -> DeviceTLSDelegate {
        DeviceTLSDelegate(endpoint: nil, defaults: .standard)
    }

    private init(endpoint: (host: String, port: Int)?, defaults: UserDefaults) {
        self.endpoint = endpoint
        self.defaults = defaults
    }

    var observedFingerprint: String? {
        lock.lock()
        defer { lock.unlock() }
        return _observedFingerprint
    }

    var mismatch: DeviceCertificateMismatch? {
        lock.lock()
        defer { lock.unlock() }
        return _mismatch
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        guard let endpoint else {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }

        let policy = SecPolicyCreateSSL(true, endpoint.host as CFString)
        if SecTrustSetPolicies(trust, policy) == errSecSuccess,
           SecTrustEvaluateWithError(trust, nil) {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }

        guard let fingerprint = DeviceCertificatePins.leafFingerprint(of: trust),
              accept(fingerprint, host: endpoint.host, port: endpoint.port) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func accept(_ fingerprint: String, host: String, port: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if let expected = DeviceCertificatePins.pin(host: host, port: port, defaults: defaults) ?? _observedFingerprint,
           expected != fingerprint {
            _mismatch = DeviceCertificateMismatch(host: host, port: port, pinnedFingerprint: expected, presentedFingerprint: fingerprint)
            tlsLogger.warning("certificate of \(host, privacy: .public):\(port) changed: pinned \(expected, privacy: .public), presented \(fingerprint, privacy: .public); connection stopped")
            return false
        }

        if _observedFingerprint == nil {
            _observedFingerprint = fingerprint
        }
        return true
    }
}
