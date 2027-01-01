import SwiftUI
import OverlookFoundation

struct ATXPowerSheet: View {
    var control: ATXPower
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            SheetHeading(title: "Remote PC Power", symbol: "power", detail: control.target)
                .textSelection(.enabled)
            HStack(spacing: 8) {
                if control.working { ProgressView().controlSize(.small) }
                Text(control.working ? (control.message == nil ? "Contacting KVM…" : "Checking power status…") : control.state?.description ?? "Status unavailable")
                    .fontWeight(.medium)
                Spacer()
                Button { Task { await control.refresh() } } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(control.working)
            }
            .padding(12).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            if control.state?.enabled == false {
                Text("Check the GL-ATXPC board’s USB connection to the KVM, then refresh.")
                    .foregroundStyle(.secondary)
            } else if let state = control.state, state.readyForCommands, state.poweredOn == false {
                Text("If the PC is running, you can still use its hardware buttons. Check the remote screen before continuing.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(ATXButton.allCases) { button in
                Divider()
                #if os(iOS) || os(visionOS)
                VStack(alignment: .leading, spacing: 6) {
                    powerButton(button)
                    Text(button.detail).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                #else
                HStack(spacing: 16) {
                    Text(button.detail)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    powerButton(button)
                }
                #endif
            }
            if let message = control.message {
                Text(message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            PanelFooter {
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .panelForm(width: 520)
        .task { await control.refresh() }
        .onDisappear { control.close() }
    }

    private func powerButton(_ button: ATXButton) -> some View {
        Button(role: button == .power ? nil : .destructive) {
            Task { await control.pressButton(button) }
        } label: {
            Text(button.title)
                #if os(macOS)
                .frame(width: 108)
                #endif
        }
        #if os(iOS) || os(visionOS)
        .buttonStyle(.bordered)
        #endif
        .disabled(!control.buttonsEnabled)
    }
}
