import Foundation
import OSLog
import Security

private let keychainLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "me.thebo.Overlook", category: "keychain")

public protocol DeviceCredentialStoring: Sendable {
    typealias Kind = DeviceCredentialStore.Kind
    func read(_ kind: Kind, account: String) async -> String?
    func save(_ value: String, as kind: Kind, account: String) async -> Bool
    func delete(_ kind: Kind, account: String) async
    func accounts(of kind: Kind) async -> Set<String>
}

/// Stores device credentials as generic-password items in the Keychain, with a service
/// per credential kind (scoped to the installation on iOS) and account `host:port`.
/// Items are never synchronized through iCloud and are only readable after the first
/// unlock on this device. This actor keeps blocking Keychain calls off the main actor.
public actor DeviceCredentialStore: DeviceCredentialStoring {
    public enum Kind: String, Sendable {
        case authToken = "auth-token"
        case password
        case remoteLoginPassword = "remote-login-password"

        public func label(for account: String) -> String {
            switch self {
            case .authToken:
                return "Overlook session for \(account)"
            case .password:
                return "Overlook password for \(account)"
            case .remoteLoginPassword:
                return "Overlook remote login password for \(account)"
            }
        }
    }

    private static let bundleID = Bundle.main.bundleIdentifier ?? "me.thebo.Overlook"
    private let servicePrefix: String

    #if os(macOS)
    /// The data protection keychain needs a keychain access group (provisioning profile).
    /// Builds without one get errSecMissingEntitlement and use the login keychain instead.
    private let keychains = [true, false]

    public init() {
        servicePrefix = Self.bundleID
    }
    #else
    private let keychains = [true]
    #endif

    @MainActor public init(installationDefaults: UserDefaults) {
        // iOS Keychain items can outlive app deletion; the ID must disappear with the pins.
        let key = "overlook.credentialInstallationID.v1"
        let installationID: UUID
        if let stored = installationDefaults.string(forKey: key), let id = UUID(uuidString: stored) {
            installationID = id
        } else {
            installationID = UUID()
            installationDefaults.set(installationID.uuidString, forKey: key)
        }
        servicePrefix = "\(Self.bundleID).\(installationID.uuidString)"
    }

    public nonisolated func baseQuery(_ kind: Kind, account: String?, dataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "\(servicePrefix).\(kind.rawValue)",
            kSecAttrSynchronizable as String: kCFBooleanFalse as Any,
        ]
        if let account {
            query[kSecAttrAccount as String] = account
        }
        if dataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }

    public func read(_ kind: Kind, account: String) -> String? {
        for dataProtection in keychains {
            var query = baseQuery(kind, account: account, dataProtection: dataProtection)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne

            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8) {
                return value
            }
            if status != errSecItemNotFound, status != errSecMissingEntitlement {
                log("read", kind, status)
            }
        }
        return nil
    }

    public func save(_ value: String, as kind: Kind, account: String) -> Bool {
        let attributes: [String: Any] = [
            kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        for dataProtection in keychains {
            let status = SecItemUpdate(baseQuery(kind, account: account, dataProtection: dataProtection) as CFDictionary, attributes as CFDictionary)
            if status == errSecSuccess {
                return true
            }
            if status != errSecItemNotFound, status != errSecMissingEntitlement {
                log("update", kind, status)
            }
        }

        for dataProtection in keychains {
            var item = baseQuery(kind, account: account, dataProtection: dataProtection)
            item.merge(attributes) { _, new in new }
            item[kSecAttrLabel as String] = kind.label(for: account)

            let status = SecItemAdd(item as CFDictionary, nil)
            if status == errSecSuccess {
                return true
            }
            if status != errSecMissingEntitlement {
                log("add", kind, status)
                return false
            }
        }
        return false
    }

    public func delete(_ kind: Kind, account: String) {
        for dataProtection in keychains {
            let status = SecItemDelete(baseQuery(kind, account: account, dataProtection: dataProtection) as CFDictionary)
            if status != errSecSuccess, status != errSecItemNotFound, status != errSecMissingEntitlement {
                log("delete", kind, status)
            }
        }
    }

    /// Accounts that have an item of this kind. Reads attributes only, never secrets.
    public func accounts(of kind: Kind) -> Set<String> {
        var accounts: Set<String> = []
        for dataProtection in keychains {
            var query = baseQuery(kind, account: nil, dataProtection: dataProtection)
            query[kSecReturnAttributes as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitAll

            var result: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecSuccess, let items = result as? [[String: Any]] {
                for item in items {
                    if let account = item[kSecAttrAccount as String] as? String {
                        accounts.insert(account)
                    }
                }
            } else if status != errSecItemNotFound, status != errSecMissingEntitlement {
                log("list", kind, status)
            }
        }
        return accounts
    }

    private func log(_ operation: String, _ kind: Kind, _ status: OSStatus) {
        keychainLogger.error("\(kind.rawValue, privacy: .public) \(operation, privacy: .public) failed: \(status)")
    }
}
