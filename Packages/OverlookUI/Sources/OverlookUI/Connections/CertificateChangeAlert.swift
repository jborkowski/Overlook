import SwiftUI
import OverlookDevice

/// A connection stopped because the device's certificate changed, kept so that
/// "Trust New Certificate" can retry it with the same password and Remember choice.
struct PendingCertificateChange {
    let device: KVMDevice
    let password: String?
    let twoFactorCode: String?
    let rememberPassword: Bool?
    let mismatch: DeviceCertificateMismatch
}

/// Warns that a device's certificate changed and offers to trust the new one.
/// A separate modifier keeps `ContentView.body` small enough to type-check quickly.
struct CertificateChangeAlert: ViewModifier {
    @Binding var change: PendingCertificateChange?
    let onTrust: (PendingCertificateChange) -> Void

    func body(content: Content) -> some View {
        content.alert(
            "Device Certificate Changed",
            isPresented: Binding(
                get: { change != nil },
                set: { if !$0 { change = nil } }
            ),
            presenting: change
        ) { pending in
            Button("Trust New Certificate", role: .destructive) {
                change = nil
                onTrust(pending)
            }
            Button("Cancel", role: .cancel) {
                change = nil
            }
        } message: { pending in
            Text(pending.mismatch.warningMessage)
        }
    }
}
