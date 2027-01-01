import AppIntents
import AppKit
import CoreSpotlight
import Foundation
import OSLog
import Synchronization

private let intentsLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "me.thebo.Overlook", category: "intents")

enum OverlookURL {
    /// Extracts a machine identifier (name, host, or `host:port`) from an `overlook://` URL.
    /// Supported forms:
    /// - `overlook://connect?target=<value>` (also accepts `host` or `device` query items)
    /// - `overlook://connect/<value>`
    /// - `overlook://<value>`
    static func target(from url: URL) -> String? {
        guard url.scheme?.caseInsensitiveCompare("overlook") == .orderedSame,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }

        let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pathParts = components.path.split(separator: "/").map(String.init)

        let raw: String?
        if host.caseInsensitiveCompare("connect") == .orderedSame {
            if let queryValue = components.queryItems?.first(where: {
                ["target", "host", "device"].contains($0.name.lowercased())
            })?.value {
                raw = queryValue
            } else if pathParts.count == 1 {
                raw = pathParts[0]
            } else {
                raw = nil
            }
        } else if !host.isEmpty && pathParts.isEmpty {
            if let port = components.port {
                raw = "\(host):\(port)"
            } else {
                raw = host
            }
        } else {
            raw = nil
        }

        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }
}

struct KVMDeviceEntity: IndexedEntity, URLRepresentableEntity {
    let id: String

    @Property(title: "Name")
    var name: String

    @Property(title: "Address")
    var address: String

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "KVM Machine")
    static let defaultQuery = KVMDeviceEntityQuery()

    static var urlRepresentation: URLRepresentation {
        "overlook://connect?target=\(.id)"
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: "\(address)",
            image: .init(systemName: "display")
        )
    }

    var attributeSet: CSSearchableItemAttributeSet {
        let attributes = defaultAttributeSet
        attributes.displayName = name
        attributes.title = name
        attributes.contentDescription = address
        let host = address.split(separator: ":", maxSplits: 1).first.map(String.init) ?? address
        attributes.keywords = Array(Set([name, address, host, "Overlook", "KVM"]))
        return attributes
    }

    init(id: String, name: String, address: String) {
        self.id = id
        self.name = name
        self.address = address
    }

    init(device: KVMDevice) {
        self.init(
            id: device.connectionString.lowercased(),
            name: device.displayName,
            address: device.connectionString
        )
    }
}

struct KVMDeviceEntityQuery: EntityStringQuery {
    @Dependency var deviceManager: KVMDeviceManager

    @MainActor
    func entities(for identifiers: [String]) async throws -> [KVMDeviceEntity] {
        let wanted = Set(identifiers.map { $0.lowercased() })
        return deviceManager.savedDevices
            .filter { wanted.contains($0.connectionString.lowercased()) }
            .map(KVMDeviceEntity.init)
    }

    @MainActor
    func entities(matching string: String) async throws -> [KVMDeviceEntity] {
        let needle = string.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return deviceManager.savedDevices.map(KVMDeviceEntity.init) }
        return deviceManager.savedDevices
            .filter {
                $0.displayName.lowercased().contains(needle) ||
                    $0.connectionString.lowercased().contains(needle)
            }
            .map(KVMDeviceEntity.init)
    }

    @MainActor
    func suggestedEntities() async throws -> [KVMDeviceEntity] {
        deviceManager.savedDevices.map(KVMDeviceEntity.init)
    }
}

struct OpenKVMDeviceIntent: OpenIntent {
    static let title: LocalizedStringResource = "Connect to Machine"
    static let description = IntentDescription("Opens Overlook and connects to a saved KVM machine.")
    static let supportedModes: IntentModes = .foreground

    @Parameter(title: "Machine")
    var target: KVMDeviceEntity

    @Dependency var deviceManager: KVMDeviceManager

    static var parameterSummary: some ParameterSummary {
        Summary("Connect to \(\.$target)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let device = deviceManager.device(matchingQuery: target.id) else {
            throw KVMError.deviceNotFound
        }
        deviceManager.requestOpen(device)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        return .result()
    }
}

struct OverlookShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenKVMDeviceIntent(),
            phrases: [
                "\(.applicationName) \(\.$target)",
                "Connect to \(\.$target) in \(.applicationName)",
                "Open \(\.$target) in \(.applicationName)",
            ],
            shortTitle: "Connect to Machine",
            systemImageName: "display"
        )
    }
}

enum KVMSpotlightIndex {
    private struct Entry: Equatable, Sendable {
        let id: String
        let name: String
        let address: String
    }

    private struct State {
        var lastSynced: [Entry]?
        var pending: [Entry]?
        var token: UUID?
        var task: Task<Void, Never>?
    }

    private static let state = Mutex(State())

    static func sync(devices: [KVMDevice]) {
        let entities = devices.map(KVMDeviceEntity.init)
        let entries = entities.map { Entry(id: $0.id, name: $0.name, address: $0.address) }
        let token = UUID()
        let previous: Task<Void, Never>? = state.withLock { current in
            if current.pending == entries || (current.task == nil && current.lastSynced == entries) {
                return nil
            }
            let old = current.task
            current.pending = entries
            current.token = token
            current.task = Task.detached(priority: .utility) {
                await old?.value
                guard !Task.isCancelled else { return }
                let index = CSSearchableIndex.default()
                var succeeded = false
                do {
                    try await index.deleteAppEntities(ofType: KVMDeviceEntity.self)
                    if !Task.isCancelled, !entities.isEmpty {
                        try await index.indexAppEntities(entities)
                    }
                    succeeded = !Task.isCancelled
                } catch {
                    intentsLogger.error("Spotlight sync failed: \(error.localizedDescription, privacy: .public)")
                }
                if !Task.isCancelled {
                    OverlookShortcuts.updateAppShortcutParameters()
                }
                state.withLock { done in
                    guard done.token == token else { return }
                    if succeeded { done.lastSynced = entries }
                    done.pending = nil
                    done.token = nil
                    done.task = nil
                }
            }
            return old
        }
        previous?.cancel()
    }
}
