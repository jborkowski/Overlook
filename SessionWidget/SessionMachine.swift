import AppIntents
import Foundation
import WidgetKit

struct SessionMachine: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String

    static let widgetKind = "OverlookSession"
    private static let group = "group.me.thebo.Overlook"
    private static let key = "sessionMachines"

    static var saved: [Self] {
        guard let data = UserDefaults(suiteName: group)?.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }

    static func publish(_ machines: [Self]) {
        guard machines != saved, let data = try? JSONEncoder().encode(machines) else { return }
        UserDefaults(suiteName: group)?.set(data, forKey: key)
        WidgetCenter.shared.reloadTimelines(ofKind: widgetKind)
    }
}

struct ToggleSessionIntent: AppIntent {
    static let title: LocalizedStringResource = "Toggle Session"
    static var supportedModes: IntentModes { .foreground }
    static var isDiscoverable: Bool { false }

    struct Actions: Sendable {
        let toggle: @MainActor @Sendable (String) -> Void
    }

    @Dependency private var actions: Actions
    @Parameter(title: "Machine") var address: String

    init() {}

    init(address: String) {
        self.address = address
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        actions.toggle(address)
        return .result()
    }
}
