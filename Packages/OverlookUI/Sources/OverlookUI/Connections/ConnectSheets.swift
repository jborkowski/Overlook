import SwiftUI
#if os(macOS)
import AppKit
#endif
import OverlookDevice

#if os(macOS)
struct ConnectionDevicePicker: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    let devices: [KVMDevice]
    @Binding var selection: KVMDevice?

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.controlSize = .large
        button.alignment = .left
        button.cell?.lineBreakMode = .byTruncatingMiddle
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        button.setAccessibilityLabel("Device")
        button.target = context.coordinator
        button.action = #selector(Coordinator.choose(_:))
        return button
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: nsView.intrinsicContentSize.height)
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        context.coordinator.picker = self
        button.isEnabled = isEnabled
        let matches = button.numberOfItems == devices.count && zip(button.itemArray, devices).allSatisfy { item, device in
            item.representedObject as? String == device.id && item.title == device.displayName
        }
        if !matches {
            let menu = NSMenu()
            for device in devices {
                let item = NSMenuItem(title: device.displayName, action: nil, keyEquivalent: "")
                item.representedObject = device.id
                item.toolTip = device.connectionString
                menu.addItem(item)
            }
            button.menu = menu
        }
        if let index = devices.firstIndex(where: { $0.id == selection?.id }), button.indexOfSelectedItem != index {
            button.selectItem(at: index)
        }
        button.toolTip = selection?.displayName
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor final class Coordinator: NSObject {
        var picker: ConnectionDevicePicker
        init(_ picker: ConnectionDevicePicker) { self.picker = picker }
        @objc func choose(_ sender: NSPopUpButton) {
            guard let id = sender.selectedItem?.representedObject as? String,
                  let device = picker.devices.first(where: { $0.id == id }) else { return }
            picker.selection = device
        }
    }
}
#elseif os(iOS) || os(visionOS)
struct ConnectionDevicePicker: View {
    let devices: [KVMDevice]
    @Binding var selection: KVMDevice?

    var body: some View {
        Picker("Device", selection: Binding(
            get: { KVMDevice.selection(in: devices, preferring: selection)?.id },
            set: { id in selection = devices.first { $0.id == id } }
        )) {
            ForEach(devices) { device in
                Text(device.displayName).tag(Optional(device.id))
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif

struct AutomaticConnectionToggle: View {
    @Environment(KVMDeviceManager.self) private var manager
    let device: KVMDevice

    var body: some View {
        Toggle("Connect automatically on launch", isOn: Binding(
            get: { manager.automaticallyConnects(to: device) },
            set: { enabled in
                if enabled { manager.setAutomaticConnection(to: device) }
                else if manager.automaticallyConnects(to: device) { manager.setAutomaticConnection(to: nil) }
            }
        ))
        .toggleStyle(.switch).controlSize(.small)
        .help("Only one device can connect when Overlook opens.")
        .accessibilityHint("Connect to \(device.displayName) when Overlook opens.")
    }
}

struct AddDeviceSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var hostPort = ""
    @State private var port = "443"
    @State private var connectionName = ""
    let onSave: (KVMAddress, String) -> Void

    private enum Field { case address, port, name }
    @FocusState private var focusedField: Field?

    private var address: KVMAddress? { KVMAddress(hostPort, port: port) }

    private func save() {
        guard let address else { return }
        onSave(address, connectionName)
        dismiss()
    }

    private var validPort: Bool {
        let value = port.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || (1...65535).contains(Int(value) ?? 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SheetHeading(title: "Add Device", symbol: "plus.rectangle.on.rectangle",
                         detail: "Save a KVM address to your device list.")
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Host or IP address").fontWeight(.medium)
                    TextField("kvm.local", text: $hostPort)
                        .accessibilityLabel("Host or IP address").focused($focusedField, equals: .address)
                        #if os(iOS) || os(visionOS)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .submitLabel(.next).onSubmit { focusedField = .port }
                        #endif
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Port").fontWeight(.medium)
                    TextField("443", text: $port)
                        .accessibilityLabel("Port").focused($focusedField, equals: .port)
                        #if os(iOS) || os(visionOS)
                        .keyboardType(.numbersAndPunctuation)
                        .submitLabel(.next).onSubmit { focusedField = .name }
                        #endif
                }
                .frame(width: 84)
            }
            if !validPort {
                Text("Enter a port between 1 and 65535.").foregroundStyle(.red)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Connection name (optional)").fontWeight(.medium)
                TextField("e.g. Office PC", text: $connectionName)
                    .accessibilityLabel("Connection name").focused($focusedField, equals: .name)
                    #if os(iOS) || os(visionOS)
                    .submitLabel(.done).onSubmit(save)
                    #endif
            }
            PanelFooter {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Device", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(address == nil)
            }
        }
        .controlSize(.large).textFieldStyle(.roundedBorder)
        .panelForm(width: 456)
        .onAppear { focusedField = .address }
    }
}

struct RemoteLoginPasswordSheet: View {
    @Environment(\.dismiss) private var dismiss

    let device: KVMDevice
    let hasExistingPassword: Bool
    let initialPressReturn: Bool
    let onSave: (_ password: String, _ pressReturn: Bool) -> Void
    let onClear: () -> Void

    @State private var password = ""
    @State private var pressReturn: Bool
    @FocusState private var passwordFocused: Bool

    init(
        device: KVMDevice,
        hasExistingPassword: Bool,
        initialPressReturn: Bool,
        onSave: @escaping (_ password: String, _ pressReturn: Bool) -> Void,
        onClear: @escaping () -> Void
    ) {
        self.device = device
        self.hasExistingPassword = hasExistingPassword
        self.initialPressReturn = initialPressReturn
        self.onSave = onSave
        self.onClear = onClear
        _pressReturn = State(initialValue: initialPressReturn)
    }

    private func save() {
        guard !password.isEmpty else { return }
        onSave(password, pressReturn)
        dismiss()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeading(
                title: "Remote Login Password",
                symbol: "person.badge.key.fill",
                detail: "Store the OS login password for \(device.displayName) (\(device.connectionString)) in Keychain, separate from the KVM admin password."
            )
            SecureField("Remote machine login password", text: $password)
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .focused($passwordFocused)
                .accessibilityLabel("Remote machine login password")
                #if os(iOS) || os(visionOS)
                .submitLabel(.done).onSubmit(save)
                #endif
            Toggle("Press Return after typing", isOn: $pressReturn)
            PanelFooter {
                if hasExistingPassword {
                    Button("Clear Saved Password", role: .destructive) {
                        onClear()
                        dismiss()
                    }
                }
            } actions: {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(password.isEmpty)
            }
        }
        .panelForm(width: 456)
        .onAppear { passwordFocused = true }
        .onDisappear { password = "" }
    }
}
