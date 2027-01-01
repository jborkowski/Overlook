import Foundation
import SwiftUI
import OverlookDevice

/// What the password sheet shows. Presented as the sheet's item, because a sheet shown with a
/// flag can be built from the values these had before the prompt was set up.
struct PasswordPrompt: Identifiable {
    let id = UUID()
    let device: KVMDevice
    let message: String
    let needsTwoFactorCode: Bool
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

    private func connect() {
        guard !isIncomplete else { return }
        onConnect()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SheetHeading(title: "Sign in to the KVM", symbol: "lock.fill", detail: message)
            SecureField("Password", text: $password)
                .textFieldStyle(.roundedBorder).controlSize(.large).focused($focusedField, equals: .password)
                #if os(iOS) || os(visionOS)
                .textContentType(.password)
                .submitLabel(needsTwoFactorCode ? .next : .go)
                .onSubmit { if needsTwoFactorCode { focusedField = .twoFactorCode } else { connect() } }
                #endif
            if needsTwoFactorCode {
                TextField("2FA code", text: $twoFactorCode)
                    .textFieldStyle(.roundedBorder).controlSize(.large)
                    .textContentType(.oneTimeCode)
                    .focused($focusedField, equals: .twoFactorCode)
                    #if os(iOS) || os(visionOS)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.go).onSubmit(connect)
                    #endif
            }
            Toggle("Remember password in Keychain", isOn: $rememberPassword)
            PanelFooter {
                Button("Cancel") {
                    onCancel()
                }
                .keyboardShortcut(.cancelAction)
                Button("Connect", action: connect)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isIncomplete)
            }
        }
        .panelForm(width: 456)
        .onAppear { focusedField = needsTwoFactorCode && !password.isEmpty ? .twoFactorCode : .password }
    }
}
