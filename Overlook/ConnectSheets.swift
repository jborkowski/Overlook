import SwiftUI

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

struct SheetHeading<Subtitle: View, Trailing: View>: View {
    enum Size: Sendable {
        case regular
        case compact

        var badgeSize: CGFloat {
            switch self {
            case .regular: 42
            case .compact: 40
            }
        }

        var iconSize: CGFloat {
            switch self {
            case .regular: 20
            case .compact: 18
            }
        }

        var spacing: CGFloat {
            switch self {
            case .regular: 14
            case .compact: 12
            }
        }
    }

    let title: String
    let symbol: String
    let size: Size
    let badgeStyle: AnyShapeStyle?
    let showsDivider: Bool
    @ViewBuilder let subtitle: Subtitle
    @ViewBuilder let trailing: Trailing

    init(
        title: String,
        symbol: String,
        size: Size = .regular,
        badgeStyle: AnyShapeStyle? = nil,
        showsDivider: Bool = false,
        @ViewBuilder subtitle: () -> Subtitle,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.symbol = symbol
        self.size = size
        self.badgeStyle = badgeStyle
        self.showsDivider = showsDivider
        self.subtitle = subtitle()
        self.trailing = trailing()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: size.spacing) {
                Image(systemName: symbol)
                    .font(.system(size: size.iconSize, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: size.badgeSize, height: size.badgeSize)
                    .background(badgeStyle ?? AnyShapeStyle(Color.accentColor.gradient),
                                in: RoundedRectangle(cornerRadius: 11))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(size == .compact ? .title3.bold() : .title2.bold())
                    subtitle
                        .font(size == .compact ? .callout : .body)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if Trailing.self != EmptyView.self {
                    Spacer(minLength: 8)
                    trailing
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if showsDivider {
                Divider()
            }
        }
    }
}

extension SheetHeading where Subtitle == Text, Trailing == EmptyView {
    init(
        title: String,
        symbol: String,
        detail: String,
        size: Size = .regular,
        badgeStyle: AnyShapeStyle? = nil,
        showsDivider: Bool = false
    ) {
        self.init(title: title, symbol: symbol, size: size, badgeStyle: badgeStyle, showsDivider: showsDivider) {
            Text(detail)
        } trailing: {
            EmptyView()
        }
    }
}

extension SheetHeading where Subtitle == Text {
    init(
        title: String,
        symbol: String,
        detail: String,
        size: Size = .regular,
        badgeStyle: AnyShapeStyle? = nil,
        showsDivider: Bool = false,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.init(title: title, symbol: symbol, size: size, badgeStyle: badgeStyle, showsDivider: showsDivider, subtitle: {
            Text(detail)
        }, trailing: trailing)
    }
}

extension SheetHeading where Trailing == EmptyView {
    init(
        title: String,
        symbol: String,
        size: Size = .regular,
        badgeStyle: AnyShapeStyle? = nil,
        showsDivider: Bool = false,
        @ViewBuilder subtitle: () -> Subtitle
    ) {
        self.init(title: title, symbol: symbol, size: size, badgeStyle: badgeStyle, showsDivider: showsDivider, subtitle: subtitle) {
            EmptyView()
        }
    }
}

struct PanelFooter<Leading: View, Actions: View>: View {
    let showsDivider: Bool
    let spacing: CGFloat
    @ViewBuilder let leading: Leading
    @ViewBuilder let actions: Actions

    init(
        showsDivider: Bool = true,
        spacing: CGFloat = 14,
        @ViewBuilder leading: () -> Leading,
        @ViewBuilder actions: () -> Actions
    ) {
        self.showsDivider = showsDivider
        self.spacing = spacing
        self.leading = leading()
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: spacing) {
            if showsDivider {
                Divider()
            }
            HStack(spacing: 10) {
                leading
                Spacer(minLength: 8)
                actions
            }
        }
    }
}

extension PanelFooter where Leading == EmptyView {
    init(
        showsDivider: Bool = true,
        spacing: CGFloat = 14,
        @ViewBuilder actions: () -> Actions
    ) {
        self.init(showsDivider: showsDivider, spacing: spacing, leading: { EmptyView() }, actions: actions)
    }
}

struct KVMAddress: Equatable {
    let host: String
    let port: Int

    init?(_ input: String, port portText: String) {
        let address = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let field = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty, address.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let defaultPort = Int(field.isEmpty ? "443" : field), (1...65535).contains(defaultPort) else { return nil }
        let url = address.contains("://") ? address : "https://\(address)"
        guard let parts = URLComponents(string: url),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/",
              let host = parts.host, !host.isEmpty else { return nil }
        let authority = url.dropFirst((parts.scheme?.count ?? 0) + 3).prefix { $0 != "/" }
        let suffix = authority.dropFirst(host.count)
        if suffix.isEmpty {
            port = defaultPort
        } else {
            guard suffix.first == ":", let value = Int(suffix.dropFirst()), (1...65535).contains(value) else { return nil }
            port = value
        }
        self.host = host.lowercased()
    }
}

struct ManualConnectSheet: View {
    @Binding var isPresented: Bool
    @Binding var hostPort: String
    @Binding var port: String
    @Binding var password: String
    @State private var connectionName = ""

    let savingOnly: Bool
    let onConnect: (String) -> Void

    @FocusState private var addressFocused: Bool

    private var validPort: Bool {
        let value = port.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || (1...65535).contains(Int(value) ?? 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            SheetHeading(title: savingOnly ? "Add Device" : "Connect to a KVM",
                         symbol: savingOnly ? "plus.rectangle.on.rectangle" : "display.2",
                         detail: savingOnly ? "Save a KVM address to your device list." : "Enter the device’s address on your network.")
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Host or IP address").fontWeight(.medium)
                    TextField("kvm.local", text: $hostPort)
                        .accessibilityLabel("Host or IP address").focused($addressFocused)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("Port").fontWeight(.medium)
                    TextField("443", text: $port).accessibilityLabel("Port")
                }
                .frame(width: 84)
            }
            if !validPort {
                Text("Enter a port between 1 and 65535.").foregroundStyle(.red)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Connection name (optional)").fontWeight(.medium)
                TextField("e.g. Office PC", text: $connectionName)
                    .accessibilityLabel("Connection name")
            }
            if !savingOnly {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Password").fontWeight(.medium)
                    SecureField("Optional", text: $password).accessibilityLabel("Password")
                }
            }
            PanelFooter {
                Button("Cancel") { isPresented = false }.keyboardShortcut(.cancelAction)
                Button(savingOnly ? "Add Device" : "Connect") {
                    onConnect(connectionName)
                    isPresented = false
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!validPort || KVMAddress(hostPort, port: port) == nil)
            }
        }
        .controlSize(.large).textFieldStyle(.roundedBorder)
        .padding(24).frame(width: 456)
        .onAppear { addressFocused = true }
        .onDisappear { password = "" }
    }
}

struct PasswordPromptSheet: View {
    @Binding var password: String
    @Binding var twoFactorCode: String
    @Binding var rememberPassword: Bool

    let needsTwoFactorCode: Bool
    let message: String

    let onCancel: () -> Void
    let onConnect: () -> Void

    private enum Field {
        case password
        case twoFactorCode
    }

    @FocusState private var focusedField: Field?

    private var isIncomplete: Bool {
        password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || (needsTwoFactorCode && twoFactorCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeading(title: "Sign in to the KVM", symbol: "lock.fill", detail: message)
            SecureField("Password", text: $password)
                .textFieldStyle(.roundedBorder).controlSize(.large).focused($focusedField, equals: .password)
            if needsTwoFactorCode {
                TextField("2FA code", text: $twoFactorCode)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
                    .textContentType(.oneTimeCode)
                    .focused($focusedField, equals: .twoFactorCode)
            }
            Toggle("Remember password in Keychain", isOn: $rememberPassword)
            PanelFooter {
                Button("Cancel") {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)
                Button("Connect") {
                    onConnect()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(isIncomplete)
            }
        }
        .padding(24).frame(width: 456)
        .onAppear { focusedField = needsTwoFactorCode && !password.isEmpty ? .twoFactorCode : .password }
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
                Button("Save") {
                    onSave(password, pressReturn)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(password.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 456)
        .onAppear { passwordFocused = true }
        .onDisappear { password = "" }
    }
}
