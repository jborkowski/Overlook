import Foundation
import Network
import Synchronization

extension KVMDeviceManager {
    func setupNetworkMonitoring() {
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

    func stopNetworkMonitoring() {
        networkMonitor?.cancel()
        networkMonitor = nil
    }

    public func cancelScan() {
        scanTask?.cancel()
    }

    public func scanForDevices() {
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
                #if os(iOS) || os(visionOS)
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
        if error is CancellationError { return true }
        let nsError = error as NSError
        guard nsError.domain == NSURLErrorDomain else { return false }
        switch nsError.code {
        case NSURLErrorCannotConnectToHost,
             NSURLErrorTimedOut,
             NSURLErrorNetworkConnectionLost,
             NSURLErrorCannotFindHost,
             NSURLErrorCancelled:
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
            guard !Task.isCancelled else { return .unreachable }
            for path in paths {
                guard !Task.isCancelled else { return .unreachable }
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
                    if Task.isCancelled || Self.isUnreachableError(error) {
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
            guard !Task.isCancelled else { return false }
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
                    guard !Task.isCancelled else { return false }
                    data.append(byte)
                    if data.count >= 4096 { break }
                }
                let text = String(decoding: data, as: UTF8.self).lowercased()

                if text.contains("kvmd") || text.contains("glkvm") || text.contains("comet") || text.contains("kvm") {
                    return true
                }
            } catch {
                if Task.isCancelled || Self.isUnreachableError(error) {
                    return false
                }
                continue
            }
        }

        return false
    }

    func removeDuplicates(from devices: [KVMDevice]) -> [KVMDevice] {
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

    func validateDeviceConnection(_ device: KVMDevice) async throws -> Bool {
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
}
