import AppIntents
import AppKit
import CoreSpotlight
import Foundation
import OSLog

private let intentsLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.rcawston.Overlook", category: "intents")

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
    static func sync(devices: [KVMDevice]) {
        let entities = devices.map(KVMDeviceEntity.init)
        Task.detached(priority: .utility) {
            let index = CSSearchableIndex.default()
            do {
                try await index.deleteAppEntities(ofType: KVMDeviceEntity.self)
                if !entities.isEmpty {
                    try await index.indexAppEntities(entities)
                }
            } catch {
                intentsLogger.error("Spotlight sync failed: \(error.localizedDescription, privacy: .public)")
            }
            OverlookShortcuts.updateAppShortcutParameters()
        }
    }
}
