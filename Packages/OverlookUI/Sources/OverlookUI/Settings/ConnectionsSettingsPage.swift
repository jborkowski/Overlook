import SwiftUI
import OverlookDevice

extension WebUISettingsPanel {
    private var otherActiveDevice: KVMDevice? {
        guard let connected = kvmDeviceManager.connectedDevice, let selectedDevice,
              !connected.matches(host: selectedDevice.host, port: selectedDevice.port) else { return nil }
        return connected
    }

    @ViewBuilder var connectionsPage: some View {
        Section("Connection") {
            HStack(spacing: 8) {
                Circle()
                    .fill(isConnected ? Color.green : Color.secondary)
                    .frame(width: 7, height: 7)
                Text(isConnected ? (kvmDeviceManager.connectedDevice?.displayName ?? "Connected") : isConnecting ? "Connecting…" : "Disconnected")
                    .foregroundStyle(isConnected ? .primary : .secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                if isConnected {
                    Button(otherActiveDevice.map { "Disconnect from \($0.displayName)" } ?? "Disconnect") {
                        onDisconnect()
                    }
                    #if os(iOS) || os(visionOS)
                    .buttonStyle(.borderless)
                    #endif
                    .disabled(isConnecting)
                    if otherActiveDevice != nil, let selected = selectedDevice {
                        Button("Switch to \(selected.displayName)") {
                            onConnect(selected)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(isConnecting)
                    }
                } else if let device = selectedDevice {
                    Button(isConnecting ? "Connecting…" : "Connect") {
                        onConnect(device)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isConnecting)
                }
            }
        }
        Section("Devices") {
            HStack {
                Button {
                    kvmDeviceManager.scanForDevices()
                } label: {
                    Label(kvmDeviceManager.isScanning ? "Scanning…" : "Scan", systemImage: "arrow.clockwise")
                }
                .disabled(kvmDeviceManager.isScanning || isConnecting)
                Button {
                    showingAddDevice = true
                } label: {
                    Label("Add Device…", systemImage: "plus")
                }
                .disabled(isConnecting)
                Spacer()
            }
            #if os(iOS) || os(visionOS)
            .buttonStyle(.borderless)
            #endif
            if let savedDeviceAddress {
                Label("Saved \(savedDeviceAddress)", systemImage: "checkmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            ConnectionsDeviceControls(
                selectedDevice: $selectedDevice,
                devices: kvmDeviceManager.availableDevices,
                connectedDevice: kvmDeviceManager.connectedDevice,
                isScanning: kvmDeviceManager.isScanning,
                isConnecting: isConnecting,
                selectedDeviceHasSavedPassword: selectedDevice.map { kvmDeviceManager.hasSavedPassword(for: $0) } ?? false,
                onForgetSelectedDevice: onForgetDevice,
                onForgetSelectedPassword: { device in
                    kvmDeviceManager.forgetSavedPassword(for: device)
                },
                selectedDeviceHasSavedRemoteLoginPassword: selectedDevice.map { kvmDeviceManager.hasSavedRemoteLoginPassword(for: $0) } ?? false,
                onForgetSelectedRemoteLoginPassword: { device in
                    kvmDeviceManager.forgetRemoteLoginPassword(for: device)
                },
                onRequestEditRemoteLoginPassword: { device in
                    editingRemoteLoginPasswordDevice = device
                }
            )
        }
        if isConnected {
            Section("Stream") {
                ConnectionStatisticsView(isRenderingPaused: isRenderingPaused)
            }
        }
    }
}
