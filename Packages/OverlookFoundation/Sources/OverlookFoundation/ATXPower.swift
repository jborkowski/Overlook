import Foundation
import Observation

/// The GL-ATXPC driver returns a top-level power string and placeholder LEDs.
/// Other kvmd drivers only expose a power LED.
public struct ATXState: Decodable, Equatable, Sendable {
    public let enabled: Bool
    public let busy: Bool
    public let poweredOn: Bool?

    private enum CodingKeys: String, CodingKey { case enabled, busy, power, leds }
    private struct LEDs: Decodable { let power: Bool? }

    public init(enabled: Bool, busy: Bool, poweredOn: Bool? = nil) {
        self.enabled = enabled
        self.busy = busy
        self.poweredOn = enabled ? poweredOn : nil
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decode(Bool.self, forKey: .enabled)
        busy = try values.decode(Bool.self, forKey: .busy)
        if !enabled {
            poweredOn = nil
        } else if values.contains(.power) {
            if let value = try? values.decode(Bool.self, forKey: .power) {
                poweredOn = value
            } else {
                let text = try values.decodeIfPresent(String.self, forKey: .power)
                switch text?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                case "on": poweredOn = true
                case "off": poweredOn = false
                default: poweredOn = nil
                }
            }
        } else {
            poweredOn = try values.decodeIfPresent(LEDs.self, forKey: .leds)?.power
        }
    }

    public var description: String {
        if !enabled { return "ATX board unavailable" }
        if busy { return "ATX board busy" }
        switch poweredOn {
        case true: return "Board reports power on"
        case false: return "Board reports power off"
        case nil: return "Board power reading unknown"
        }
    }

    /// A board can report off while the PC is running. Button availability follows
    /// the board's readiness.
    public var readyForCommands: Bool { enabled && !busy }
}

public extension ATXState {
    var isBoardAvailable: Bool { enabled }
}

public enum ATXButton: String, CaseIterable, Identifiable, Sendable {
    case power
    case reset
    case powerLong = "power_long"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .power: return "Press Power"
        case .reset: return "Restart"
        case .powerLong: return "Force Off"
        }
    }

    public var detail: String {
        switch self {
        case .power: return "Short press. Starts the PC or lets its operating system handle the power button."
        case .reset: return "Presses the PC’s reset button. A running PC may restart immediately and lose unsaved work."
        case .powerLong: return "Long press. Forces the PC off and can cause data loss."
        }
    }
}

public enum ATXError: Error, Sendable {
    case rejected
    case httpStatus(Int)
}

/// One sheet is bound to the exact KVM session that opened it.
@MainActor
@Observable
public final class ATXPower: Identifiable {
    public let target: String
    public private(set) var state: ATXState?
    public private(set) var working = false
    public private(set) var message: String?
    @ObservationIgnored private let read: () async throws -> ATXState
    @ObservationIgnored private let press: (ATXButton) async throws -> Void
    @ObservationIgnored private let isCurrent: () -> Bool
    @ObservationIgnored private let pause: (Duration) async throws -> Void
    @ObservationIgnored private var closed = false

    public init(target: String, read: @escaping () async throws -> ATXState,
                press: @escaping (ATXButton) async throws -> Void, isCurrent: @escaping () -> Bool,
                pause: @escaping (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.target = target
        self.read = read
        self.press = press
        self.isCurrent = isCurrent
        self.pause = pause
    }

    public var active: Bool { !closed && isCurrent() }
    public func close() { closed = true }

    public var buttonsEnabled: Bool { active && !working && state?.readyForCommands == true }

    public func refresh() async {
        guard active, !working else { return }
        working = true
        defer { working = false }
        message = nil
        do {
            state = try await read()
        } catch {
            state = nil
            message = "Couldn’t read ATX status. Check the board and KVM connection, then refresh."
        }
    }

    public func pressButton(_ button: ATXButton) async {
        guard buttonsEnabled, let previous = state else { return }
        working = true
        defer { working = false }
        message = nil
        // A short press can have the opposite effect if the PC changed state since the last read.
        do {
            let latest = try await read()
            guard active, !Task.isCancelled else { return }
            state = latest
            guard latest == previous, latest.readyForCommands else {
                message = "ATX status changed. No button was pressed. Check the status again."
                return
            }
        } catch {
            state = nil
            message = "Couldn’t verify ATX status. No button was pressed."
            return
        }

        do {
            try await press(button)
        } catch {
            // A missing reply does not tell us whether the hardware reacted.
            // Every failure requires an explicit refresh before another press.
            state = nil
            switch error {
            case ATXError.rejected:
                message = "The KVM rejected \(button.title). Check the board and refresh."
            case ATXError.httpStatus(let status):
                message = "The KVM returned HTTP \(status) for \(button.title). Check the PC and refresh before trying again."
            default:
                message = "No confirmation from the KVM. Check the PC before trying again. The command was sent only once."
            }
            return
        }
        guard active else { return }
        message = "The KVM accepted \(button.title). Check the video to confirm the PC responded."
        // Acknowledgement only means queued. Give the hardware pulse time to finish,
        // then poll status while busy. Never submit another click from this loop.
        state = nil
        do {
            try await pause(button == .powerLong ? .milliseconds(6700) : .milliseconds(900))
            for attempt in 0..<5 {
                guard active, !Task.isCancelled else { return }
                let latest = try await read()
                guard active else { return }
                state = latest
                if !latest.busy { return }
                if attempt < 4 { try await pause(.seconds(1)) }
            }
            message = "The KVM accepted \(button.title) and is still busy. Check the PC, then refresh."
        } catch {
            state = nil
            message = "The KVM accepted \(button.title), but its updated power state is unavailable. Check the PC, then refresh."
        }
    }
}
