import AppIntents
#if os(macOS)
import AppKit
#endif
import CoreSpotlight
import Foundation
import OSLog
import Synchronization

private let intentsLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "me.thebo.Overlook", category: "intents")

public struct OverlookDeviceIntentsPackage: AppIntentsPackage {}

public enum OverlookURL {
    public enum Action: Equatable, Sendable {
        case connect(String)
        case disconnect(String?)
    }

    /// Parses an `overlook://` URL into a connect or disconnect action.
    /// Supported forms:
    /// - `overlook://connect?target=<value>` (also accepts `host` or `device` query items)
    /// - `overlook://connect/<value>`
    /// - `overlook://<value>`
    /// - `overlook://disconnect` or `overlook://disconnect/`
    /// - `overlook://disconnect?target=<value>` (also accepts `host` or `device` query items)
    /// - `overlook://disconnect/<value>`
    public static func action(from url: URL) -> Action? {
        guard url.scheme?.caseInsensitiveCompare("overlook") == .orderedSame,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return nil
        }

        let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pathParts = components.path.split(separator: "/").map(String.init)

        if host.caseInsensitiveCompare("connect") == .orderedSame {
            guard let target = extractTarget(from: components, pathParts: pathParts),
                  let value = target else { return nil }
            return .connect(value)
        }

        if host.caseInsensitiveCompare("disconnect") == .orderedSame {
            guard let target = extractTarget(from: components, pathParts: pathParts) else {
                return nil
            }
            return .disconnect(target)
        }

        guard !host.isEmpty, pathParts.isEmpty else { return nil }
        return .connect(components.port.map { "\(host):\($0)" } ?? host)
    }

    /// Extracts a machine identifier (name, host, or `host:port`) from a connect `overlook://` URL.
    public static func target(from url: URL) -> String? {
        guard case .connect(let target) = action(from: url) else { return nil }
        return target
    }

    /// Returns `.some(value)` for a valid target, `.some(nil)` when absent, or `nil`
    /// when a matching query item is blank or more than one path segment is present.
    private static func extractTarget(from components: URLComponents, pathParts: [String]) -> String?? {
        if let queryItem = components.queryItems?.first(where: {
            ["target", "host", "device"].contains($0.name.lowercased())
        }) {
            let trimmed = queryItem.value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : .some(trimmed)
        }
        if pathParts.isEmpty {
            return .some(nil)
        }
        guard pathParts.count == 1 else { return nil }
        let trimmed = pathParts[0].trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : .some(trimmed)
    }
}

public struct KVMDeviceEntity: IndexedEntity, URLRepresentableEntity {
    public let id: String

    @Property(title: "Name")
    public var name: String

    @Property(title: "Address")
    public var address: String

    public static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "KVM Machine")
    public static let defaultQuery = KVMDeviceEntityQuery()

    public static var urlRepresentation: URLRepresentation {
        "overlook://connect?target=\(.id)"
    }

    public var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(name)",
            subtitle: "\(address)",
            image: .init(systemName: "display")
        )
    }

    public var attributeSet: CSSearchableItemAttributeSet {
        let attributes = defaultAttributeSet
        attributes.displayName = name
        attributes.title = name
        attributes.contentDescription = address
        let host = address.split(separator: ":", maxSplits: 1).first.map(String.init) ?? address
        attributes.keywords = Array(Set([name, address, host, "Overlook", "KVM"]))
        return attributes
    }

    public init(id: String, name: String, address: String) {
        self.id = id
        self.name = name
        self.address = address
    }

    public init(device: KVMDevice) {
        self.init(
            id: device.connectionString.lowercased(),
            name: device.displayName,
            address: device.connectionString
        )
    }
}

public struct KVMDeviceEntityQuery: EntityStringQuery {
    @Dependency public var deviceManager: KVMDeviceManager

    public init() {}

    @MainActor
    public func entities(for identifiers: [String]) async throws -> [KVMDeviceEntity] {
        let wanted = Set(identifiers.map { $0.lowercased() })
        return deviceManager.savedDevices
            .filter { wanted.contains($0.connectionString.lowercased()) }
            .map(KVMDeviceEntity.init)
    }

    @MainActor
    public func entities(matching string: String) async throws -> [KVMDeviceEntity] {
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
    public func suggestedEntities() async throws -> [KVMDeviceEntity] {
        deviceManager.savedDevices.map(KVMDeviceEntity.init)
    }
}

public struct OpenKVMDeviceIntent: OpenIntent {
    public static let title: LocalizedStringResource = "Connect to Machine"
    public static let description = IntentDescription("Opens Overlook and connects to a saved KVM machine.")
    @available(macOS 26, iOS 26, visionOS 26, *)
    public static var supportedModes: IntentModes { .foreground }
    @available(macOS, introduced: 15, obsoleted: 26)
    @available(iOS, introduced: 18, obsoleted: 26)
    @available(visionOS, introduced: 2, obsoleted: 26)
    public static var openAppWhenRun: Bool { true }

    @Parameter(title: "Machine")
    public var target: KVMDeviceEntity

    @Dependency public var deviceManager: KVMDeviceManager

    public init() {}

    public static var parameterSummary: some ParameterSummary {
        Summary("Connect to \(\.$target)")
    }

    @MainActor
    public func perform() async throws -> some IntentResult {
        guard let device = deviceManager.device(matchingQuery: target.id) else {
            throw KVMError.deviceNotFound
        }
        deviceManager.requestOpen(device)
        #if os(macOS)
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        #endif
        return .result()
    }
}

public struct DisconnectKVMDeviceIntent: AppIntent {
    public static let title: LocalizedStringResource = "Disconnect from Machine"
    public static let description = IntentDescription("Disconnects Overlook from a saved KVM machine if it is currently connected.")
    @available(macOS 26, iOS 26, visionOS 26, *)
    public static var supportedModes: IntentModes { .background }

    @Parameter(title: "Machine")
    public var target: KVMDeviceEntity

    @Dependency public var deviceManager: KVMDeviceManager

    public init() {}

    public static var parameterSummary: some ParameterSummary {
        Summary("Disconnect from \(\.$target)")
    }

    @MainActor
    public func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let device = deviceManager.device(matchingQuery: target.id) else {
            throw KVMError.deviceNotFound
        }
        guard deviceManager.shouldDisconnect(for: device) else {
            return .result(dialog: "\(device.displayName) is not connected.")
        }
        deviceManager.requestDisconnect(device)
        return .result(dialog: "Disconnected from \(device.displayName).")
    }
}

public struct OverlookShortcuts: AppShortcutsProvider {
    public static var appShortcuts: [AppShortcut] {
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
        AppShortcut(
            intent: DisconnectKVMDeviceIntent(),
            phrases: [
                "\(.applicationName) disconnect \(\.$target)",
                "Disconnect \(\.$target) in \(.applicationName)",
                "Disconnect from \(\.$target) in \(.applicationName)",
            ],
            shortTitle: "Disconnect from Machine",
            systemImageName: "eject"
        )
    }
}

public enum KVMSpotlightIndex {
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

    public static func sync(devices: [KVMDevice]) {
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
