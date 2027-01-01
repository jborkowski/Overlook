import SwiftUI
import OverlookDevice

struct ConnectionsDeviceControls: View {
    @Binding var selectedDevice: KVMDevice?
    let devices: [KVMDevice]
    let connectedDevice: KVMDevice?
    let isScanning: Bool
    let isConnecting: Bool
    let selectedDeviceHasSavedPassword: Bool
    let onForgetSelectedDevice: (KVMDevice) -> Void
    let onForgetSelectedPassword: (KVMDevice) -> Void
    let selectedDeviceHasSavedRemoteLoginPassword: Bool
    let onForgetSelectedRemoteLoginPassword: (KVMDevice) -> Void
    let onRequestEditRemoteLoginPassword: (KVMDevice) -> Void

    @State private var forgettingDevice: KVMDevice?
    @State private var forgettingPassword: KVMDevice?
    @State private var forgettingRemoteLoginPassword: KVMDevice?

    var body: some View {
        Group {
            if let device = selectedDevice {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        ConnectionDevicePicker(devices: devices, selection: $selectedDevice)
                            .frame(maxWidth: .infinity)
                        RenameConnectionButton(device: device).fixedSize()
                        let canForget = device.id.hasPrefix("saved-")
                            && connectedDevice?.matches(host: device.host, port: device.port) != true
                        Menu {
                            Button(selectedDeviceHasSavedRemoteLoginPassword ? "Change Remote Login Password…" : "Set Remote Login Password…") {
                                onRequestEditRemoteLoginPassword(device)
                            }
                            if selectedDeviceHasSavedRemoteLoginPassword {
                                Button("Forget Remote Login Password…") {
                                    forgettingRemoteLoginPassword = device
                                }
                            }
                            if selectedDeviceHasSavedPassword {
                                Button("Forget Password…") {
                                    forgettingPassword = device
                                }
                            }
                            if canForget {
                                Divider()
                                Button("Forget Device…", role: .destructive) {
                                    forgettingDevice = device
                                }
                            }
                        } label: { Image(systemName: "ellipsis.circle") }
                        #if os(macOS)
                        .menuStyle(.borderlessButton)
                        #else
                        .frame(minWidth: 44, minHeight: 44)
                        #endif
                        .menuIndicator(.hidden).fixedSize()
                        .help("Manage device").accessibilityLabel("Manage device")
                    }
                    HStack(spacing: 8) {
                        Text(device.connectionString)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                            .help(device.connectionString)
                        Spacer(minLength: 8)
                        if selectedDeviceHasSavedPassword {
                            Label("Password saved", systemImage: "key").fixedSize()
                        }
                        if selectedDeviceHasSavedRemoteLoginPassword {
                            Label("Login password saved", systemImage: "person.badge.key").fixedSize()
                        }
                    }
                    #if os(iOS) || os(visionOS)
                    .labelStyle(.iconOnly)
                    #endif
                    .font(.callout).foregroundStyle(.secondary)
                    AutomaticConnectionToggle(device: device)
                }
                .disabled(isConnecting)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(isScanning ? "Looking for devices…" : "No devices available").font(.headline)
                    Text("Scan the network or choose Add Device to enter a KVM address.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .modifier(DeviceManagementPresentationsModifier(
            forgettingDevice: $forgettingDevice,
            forgettingPassword: $forgettingPassword,
            forgettingRemoteLoginPassword: $forgettingRemoteLoginPassword,
            onForgetDevice: onForgetSelectedDevice,
            onForgetPassword: onForgetSelectedPassword,
            onForgetRemoteLoginPassword: onForgetSelectedRemoteLoginPassword
        ))
    }
}

private struct DeviceManagementPresentationsModifier: ViewModifier {
    @Binding var forgettingDevice: KVMDevice?
    @Binding var forgettingPassword: KVMDevice?
    @Binding var forgettingRemoteLoginPassword: KVMDevice?
    let onForgetDevice: (KVMDevice) -> Void
    let onForgetPassword: (KVMDevice) -> Void
    let onForgetRemoteLoginPassword: (KVMDevice) -> Void

    func body(content: Content) -> some View {
        content
            .alert("Forget this device?", isPresented: pending($forgettingDevice), presenting: forgettingDevice) { device in
                Button("Cancel", role: .cancel) {}
                Button("Forget Device", role: .destructive) { onForgetDevice(device) }
            } message: { device in
                Text("This removes \(device.displayName) and its saved sign-in information and certificate from Overlook.")
            }
            .alert("Forget saved password?", isPresented: pending($forgettingPassword), presenting: forgettingPassword) { device in
                Button("Cancel", role: .cancel) {}
                Button("Forget Password", role: .destructive) { onForgetPassword(device) }
            } message: { device in
                Text("The password for \(device.displayName) will be removed from Keychain. The device will stay in the list.")
            }
            .alert("Forget saved login password?", isPresented: pending($forgettingRemoteLoginPassword), presenting: forgettingRemoteLoginPassword) { device in
                Button("Cancel", role: .cancel) {}
                Button("Forget Login Password", role: .destructive) { onForgetRemoteLoginPassword(device) }
            } message: { device in
                Text("The remote login password for \(device.displayName) will be removed from Keychain. The device will stay in the list.")
            }
    }

    private func pending(_ device: Binding<KVMDevice?>) -> Binding<Bool> {
        Binding(get: { device.wrappedValue != nil }, set: { if !$0 { device.wrappedValue = nil } })
    }
}
