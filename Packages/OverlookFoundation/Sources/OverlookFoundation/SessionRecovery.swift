import Foundation
import Observation

/// Keeps a single retry loop for the authenticated viewer session.
@MainActor
@Observable
public final class SessionRecovery {
    public struct Signal: Equatable, Sendable {
        public let session: ObjectIdentifier?
        public let healthy: Bool
        public let interrupted: Bool
        public let paused: Bool

        public init(session: ObjectIdentifier?, healthy: Bool, interrupted: Bool, paused: Bool = false) {
            self.session = session
            self.healthy = healthy
            self.interrupted = interrupted
            self.paused = paused
        }
    }

    public enum Phase: Equatable, Sendable {
        case idle, waiting(Int), attempting, attention(String)

        public var message: String? {
            switch self {
            case .idle: nil
            case .waiting(let seconds): "Connection lost. Retrying in \(seconds)s…"
            case .attempting: "Reconnecting…"
            case .attention(let message): message
            }
        }
    }

    public enum Result: Sendable { case retry, negotiating, attention(String) }
    public typealias Sleep = @MainActor (Int) async throws -> Void
    @ObservationIgnored private let sleep: Sleep
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var session: ObjectIdentifier?
    @ObservationIgnored private var armed = false
    @ObservationIgnored private var healthy = false
    @ObservationIgnored private var paused = false
    public private(set) var phase: Phase = .idle

    public init(sleep: @escaping Sleep = { try await Task.sleep(for: .seconds($0), tolerance: .seconds(max(1, Double($0) * 0.1))) }) {
        self.sleep = sleep
    }

    public func stop() {
        worker?.cancel()
        worker = nil
        armed = false
        paused = false
        phase = .idle
    }

    // The first foreground reconnect may fail before Wi-Fi or a VPN is back.
    public func prepareForResume(session: ObjectIdentifier) {
        stop()
        self.session = session
        armed = true
    }

    public func update(_ signal: Signal, attempt: @escaping @MainActor () async -> Result) {
        if signal.session != session {
            stop()
            session = signal.session
        }
        guard session != nil else { return }
        if signal.paused {
            paused = true
            if phase == .attempting {
                worker?.cancel()
                worker = nil
                phase = .idle
            }
            return
        }
        paused = false
        healthy = signal.healthy
        if healthy {
            if phase != .attempting { stop() }
            armed = true
            return
        }
        guard armed, signal.interrupted, worker == nil, phase == .idle else { return }
        worker = Task {
            var delay = 2
            do {
                while !Task.isCancelled {
                    phase = .waiting(delay)
                    try await sleep(delay)
                    try Task.checkCancellation()
                    while paused {
                        try await sleep(1)
                        try Task.checkCancellation()
                    }
                    if healthy { break }
                    phase = .attempting
                    let result = await attempt()
                    try Task.checkCancellation()
                    switch result {
                    case .attention(let reason):
                        phase = .attention(reason)
                        worker = nil
                        return
                    case .negotiating:
                        // ICE can become ready after signaling has finished.
                        for _ in 0..<10 where !healthy {
                            try await sleep(1)
                            try Task.checkCancellation()
                        }
                    case .retry: break
                    }
                    if healthy { break }
                    delay = min(delay * 2, 30)
                }
                try Task.checkCancellation()
                worker = nil
                phase = .idle
            } catch {
                // stop() already invalidated this worker and may have started another.
            }
        }
    }
}
