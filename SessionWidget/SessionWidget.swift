import AppIntents
import SwiftUI
import WidgetKit

extension SessionMachine: AppEntity {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Saved Machine")
    static let defaultQuery = MachineQuery()

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(id)", image: .init(systemName: "display"))
    }
}

struct MachineQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [SessionMachine] {
        SessionMachine.saved.filter { identifiers.contains($0.id) }
    }

    func suggestedEntities() async throws -> [SessionMachine] {
        SessionMachine.saved
    }

    func defaultResult() async -> SessionMachine? {
        let machines = SessionMachine.saved
        return machines.count == 1 ? machines.first : nil
    }
}

struct SessionConfiguration: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Session Switch"

    @Parameter(title: "Machine")
    var machine: SessionMachine?
}

struct SessionEntry: TimelineEntry {
    let date = Date()
    let machine: SessionMachine?
}

struct SessionProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> SessionEntry {
        SessionEntry(machine: SessionMachine(id: "office.local:443", name: "Office Mac"))
    }

    func snapshot(for configuration: SessionConfiguration, in context: Context) async -> SessionEntry {
        if context.isPreview { return placeholder(in: context) }
        return SessionEntry(machine: SessionMachine.saved.first { $0.id == configuration.machine?.id })
    }

    func timeline(for configuration: SessionConfiguration, in context: Context) async -> Timeline<SessionEntry> {
        let entry = await snapshot(for: configuration, in: context)
        return Timeline(entries: [entry], policy: .never)
    }
}

private struct WallSwitch: View {
    let machine: SessionMachine?

    var body: some View {
        Button(intent: ToggleSessionIntent(address: machine?.id ?? "")) {
            RoundedRectangle(cornerRadius: 20)
                .fill(LinearGradient(colors: [.white, Color(white: 0.79), Color(white: 0.9)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay {
                    RoundedRectangle(cornerRadius: 20)
                        .strokeBorder(.white.opacity(0.7), lineWidth: 1)
                }
                .overlay(alignment: .top) {
                    Capsule()
                        .fill(Color(white: 0.24))
                        .frame(width: 24, height: 4)
                        .shadow(color: .white, radius: 0.5, y: 1)
                        .padding(.top, 21)
                }
                .shadow(color: .black.opacity(0.65), radius: 4, y: 5)
                .padding(5)
                .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 24))
                .aspectRatio(0.68, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(machine == nil)
        .accessibilityLabel(machine.map { "Toggle session for \($0.name)" } ?? "Edit widget to choose a machine")
        .containerBackground(for: .widget) {
            LinearGradient(colors: [Color(white: 0.26), Color(white: 0.09)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
        }
    }
}

@main
struct SessionWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: SessionMachine.widgetKind, intent: SessionConfiguration.self,
                               provider: SessionProvider()) { entry in
            WallSwitch(machine: entry.machine)
        }
        .configurationDisplayName("Session Switch")
        .description("Pinch to open a saved session. Pinch again to disconnect.")
        .supportedFamilies([.systemSmall])
        .supportedMountingStyles([.elevated, .recessed])
        .widgetTexture(.glass)
    }
}
