import SwiftUI
import OverlookDevice

struct RenameConnectionButton: View {
    @Environment(KVMDeviceManager.self) private var manager
    let device: KVMDevice
    @State private var editing: KVMDevice?

    var body: some View {
        Button("Rename…") {
            editing = device
        }
        #if os(macOS)
        .buttonStyle(.link)
        #else
        .buttonStyle(.borderless)
        #endif
        .accessibilityLabel("Rename connection")
        .help("Rename \(device.displayName)")
        .sheet(item: $editing) { target in
            ConnectionNameEditor(device: target) { name in
                manager.renameDevice(target, to: name)
            }
        }
    }
}

struct ConnectionNameEditor: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var draft: String
    let device: KVMDevice
    let onSave: (String) -> Void

    init(device: KVMDevice, onSave: @escaping (String) -> Void) {
        self.device = device
        self.onSave = onSave
        _draft = State(initialValue: device.customName ?? "")
    }

    private func save() {
        onSave(draft)
        dismiss()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeading(title: "Rename Connection", symbol: "pencil", detail: device.connectionString)
            VStack(alignment: .leading, spacing: 6) {
                Text("Connection name").fontWeight(.medium)
                TextField(device.name, text: $draft)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
                    .focused($focused).accessibilityLabel("Connection name")
                    #if os(iOS) || os(visionOS)
                    .submitLabel(.done).onSubmit(save)
                    #endif
                Text("Leave blank to use the automatic name.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            PanelFooter {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
            }
        }
        .panelForm(width: 420)
        .onAppear { focused = true }
    }
}
