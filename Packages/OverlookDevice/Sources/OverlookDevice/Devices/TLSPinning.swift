import CryptoKit
import Foundation
import OSLog
import Security

private let tlsLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "me.thebo.Overlook", category: "tls")

/// SHA-256 fingerprints of device certificates, pinned on first use per `host:port`.
/// GLKVM devices serve self-signed certificates that the system cannot verify, so the
/// fingerprint seen on the first successful connection is saved and every later TLS
/// connection to that address must present the same certificate. Fingerprints are not
/// secret, so they live in UserDefaults next to the saved device list.
public enum DeviceCertificatePins {
    private static let defaultsKey = "overlook.certificate_pins.v1"

    private static func key(host: String, port: Int) -> String {
        "\(host.lowercased()):\(port)"
    }

    /// True if both addresses share one pin: same port, host names compared ignoring case.
    public static func sameAddress(host: String, port: Int, as otherHost: String, port otherPort: Int) -> Bool {
        key(host: host, port: port) == key(host: otherHost, port: otherPort)
    }

    private static func readAll(from defaults: UserDefaults) -> [String: String] {
        defaults.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
    }

    public static func pin(host: String, port: Int, defaults: UserDefaults = .standard) -> String? {
        readAll(from: defaults)[key(host: host, port: port)]
    }

    public static func setPin(_ fingerprint: String, host: String, port: Int, defaults: UserDefaults = .standard) {
        var pins = readAll(from: defaults)
        pins[key(host: host, port: port)] = fingerprint
        defaults.set(pins, forKey: defaultsKey)
    }

    public static func removePin(host: String, port: Int, from defaults: UserDefaults) {
        var pins = defaults.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
        guard pins.removeValue(forKey: key(host: host, port: port)) != nil else { return }
        defaults.set(pins, forKey: defaultsKey)
    }

    /// SHA-256 of the leaf certificate's DER encoding, as uppercase hex pairs separated by
    /// colons (the format of `openssl x509 -noout -fingerprint -sha256`).
    public static func leafFingerprint(of trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else {
            return nil
        }
        let der = SecCertificateCopyData(leaf) as Data
        return SHA256.hash(data: der).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// The first and last four bytes, for comparing fingerprints at a glance.
    public static func shortForm(_ fingerprint: String) -> String {
        let bytes = fingerprint.split(separator: ":")
        guard bytes.count > 8 else { return fingerprint }
        return bytes.prefix(4).joined(separator: ":") + "…" + bytes.suffix(4).joined(separator: ":")
    }
}

/// A device presented a different certificate than the one pinned for its address.
/// The connection was stopped during the TLS handshake, before any request, token or
/// password was sent.
public struct DeviceCertificateMismatch: Error, CustomStringConvertible, Sendable {
    public let host: String
    public let port: Int
    public let pinnedFingerprint: String
    public let presentedFingerprint: String

    public init(host: String, port: Int, pinnedFingerprint: String, presentedFingerprint: String) {
        self.host = host
        self.port = port
        self.pinnedFingerprint = pinnedFingerprint
        self.presentedFingerprint = presentedFingerprint
    }

    public var hostPort: String {
        "\(host):\(port)"
    }

    /// True if `device` is reached at the address whose pin did not match, compared the way
    /// pins are looked up (host names ignoring case).
    public func concerns(_ device: KVMDevice) -> Bool {
        DeviceCertificatePins.sameAddress(host: host, port: port, as: device.host, port: device.port)
    }

    /// The warning shown in the main window and from the menu bar.
    public var warningMessage: String {
        """
        \(hostPort) presented a different certificate than the one Overlook saved for it. Overlook stopped the connection and sent nothing.

        Saved: \(DeviceCertificatePins.shortForm(pinnedFingerprint))
        Now: \(DeviceCertificatePins.shortForm(presentedFingerprint))

        This is expected after a firmware update, a reset or a regenerated certificate. Otherwise, another device may be answering at this address. Trust the new certificate only if you know why it changed.
        """
    }

    public var description: String {
        "The certificate of \(hostPort) has changed (saved \(DeviceCertificatePins.shortForm(pinnedFingerprint)), now \(DeviceCertificatePins.shortForm(presentedFingerprint))). The connection was stopped and nothing was sent."
    }
}

/// The one place where Overlook evaluates TLS server trust for device connections:
/// the HTTP API and login, the `/api/ws` WebSocket (all through `GLKVMClient`),
/// Janus signaling (`WebRTCManager`) and the discovery probe.
///
/// With an endpoint, certificates trusted by the system CA store (e.g. Tailscale Serve
/// or a trusted local CA) are accepted without pinning so renewals never trigger false
/// mismatch alerts. Otherwise, the device's self-signed certificate is accepted only if
/// its fingerprint matches the pin for `host:port`. Without a pin yet, the first
/// certificate this session sees is accepted and kept in `observedFingerprint`, so the
/// caller can pin it once the connection succeeds; later connections in the same session
/// must match it. A mismatch cancels the handshake and is kept in `mismatch`.
///
/// Without an endpoint (discovery probes, which send no credentials), any certificate is
/// accepted and nothing is pinned.
public final class DeviceTLSDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let endpoint: (host: String, port: Int)?
    private let defaults: UserDefaults
    private let lock = NSLock()
    private var _observedFingerprint: String?
    private var _mismatch: DeviceCertificateMismatch?

    public convenience init(host: String, port: Int, defaults: UserDefaults = .standard) {
        self.init(endpoint: (host, port), defaults: defaults)
    }

    /// Accepts any certificate without pinning. Only for requests that carry no credentials.
    public static func unpinned() -> DeviceTLSDelegate {
        DeviceTLSDelegate(endpoint: nil, defaults: .standard)
    }

    private init(endpoint: (host: String, port: Int)?, defaults: UserDefaults) {
        self.endpoint = endpoint
        self.defaults = defaults
    }

    public var observedFingerprint: String? {
        lock.lock()
        defer { lock.unlock() }
        return _observedFingerprint
    }

    public var mismatch: DeviceCertificateMismatch? {
        lock.lock()
        defer { lock.unlock() }
        return _mismatch
    }

    public func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }

        guard let endpoint else {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }

        let policy = SecPolicyCreateSSL(true, endpoint.host as CFString)
        if SecTrustSetPolicies(trust, policy) == errSecSuccess,
           SecTrustEvaluateWithError(trust, nil) {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }

        guard let fingerprint = DeviceCertificatePins.leafFingerprint(of: trust),
              accept(fingerprint, host: endpoint.host, port: endpoint.port) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }

        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    public func accept(_ fingerprint: String, host: String, port: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if let expected = DeviceCertificatePins.pin(host: host, port: port, defaults: defaults) ?? _observedFingerprint,
           expected != fingerprint {
            _mismatch = DeviceCertificateMismatch(host: host, port: port, pinnedFingerprint: expected, presentedFingerprint: fingerprint)
            tlsLogger.warning("certificate of \(host, privacy: .public):\(port) changed: pinned \(expected, privacy: .public), presented \(fingerprint, privacy: .public); connection stopped")
            return false
        }

        if _observedFingerprint == nil {
            _observedFingerprint = fingerprint
        }
        return true
    }
}
