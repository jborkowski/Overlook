import Foundation
import Synchronization

public struct InputEvent: Codable, Sendable {
    public let type: String
    public let data: [String: JSONValue]

    public enum CodingKeys: String, CodingKey {
        case type
        case data
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(type, forKey: .type)
        try container.encode(data, forKey: .data)
    }

    public init(type: String, data: [String: JSONValue]) {
        self.type = type
        self.data = data
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        type = try container.decode(String.self, forKey: .type)
        data = try container.decode([String: JSONValue].self, forKey: .data)
    }
}

@MainActor
public protocol InputTransport: AnyObject {
    var isConnected: Bool { get }
    var isConnecting: Bool { get }
    var isStreamStalled: Bool { get }
    func sendInputEvent(_ event: InputEvent)
}

/// Fixed-capacity ring buffer recording HID dispatch-to-wire latency samples without
/// per-event heap allocations.
public final class HIDTransportMetrics: Sendable {
    public struct Snapshot: Equatable, Sendable {
        public let sampleCount: Int
        public let totalRecorded: Int
        public let minMicroseconds: Double
        public let p50Microseconds: Double
        public let p95Microseconds: Double
        public let p99Microseconds: Double
        public let maxMicroseconds: Double
        public let meanMicroseconds: Double

        public static let empty = Snapshot(
            sampleCount: 0,
            totalRecorded: 0,
            minMicroseconds: 0,
            p50Microseconds: 0,
            p95Microseconds: 0,
            p99Microseconds: 0,
            maxMicroseconds: 0,
            meanMicroseconds: 0
        )
    }

    private struct State: Sendable {
        var samples: [UInt64]
        var writeIndex: Int = 0
        var totalRecorded: Int = 0
    }

    public let capacity: Int
    private let state: Mutex<State>

    public init(capacity: Int = 2048) {
        let resolvedCapacity = max(1, capacity)
        self.capacity = resolvedCapacity
        self.state = Mutex(State(samples: [UInt64](repeating: 0, count: resolvedCapacity)))
    }

    public func record(nanoseconds: UInt64) {
        state.withLock { state in
            state.samples[state.writeIndex] = nanoseconds
            state.writeIndex = (state.writeIndex + 1) % capacity
            state.totalRecorded &+= 1
        }
    }

    public func record(microseconds: Double) {
        guard microseconds.isFinite, microseconds >= 0 else { return }
        record(nanoseconds: UInt64((microseconds * 1_000.0).rounded()))
    }

    public func reset() {
        state.withLock { state in
            state.writeIndex = 0
            state.totalRecorded = 0
        }
    }

    public func snapshot() -> Snapshot {
        let (activeSamples, totalRecorded) = state.withLock { state -> ([UInt64], Int) in
            let count = min(state.totalRecorded, capacity)
            guard count > 0 else { return ([], state.totalRecorded) }
            if state.totalRecorded <= capacity {
                return (Array(state.samples[0..<count]), state.totalRecorded)
            }
            var ordered = [UInt64]()
            ordered.reserveCapacity(count)
            ordered.append(contentsOf: state.samples[state.writeIndex..<capacity])
            ordered.append(contentsOf: state.samples[0..<state.writeIndex])
            return (ordered, state.totalRecorded)
        }

        guard !activeSamples.isEmpty else { return .empty }
        let sorted = activeSamples.sorted()
        let count = sorted.count
        var sum: Double = 0
        for value in sorted {
            sum += Double(value)
        }

        return Snapshot(
            sampleCount: count,
            totalRecorded: totalRecorded,
            minMicroseconds: Double(sorted[0]) / 1_000.0,
            p50Microseconds: Self.percentile(0.50, inSorted: sorted),
            p95Microseconds: Self.percentile(0.95, inSorted: sorted),
            p99Microseconds: Self.percentile(0.99, inSorted: sorted),
            maxMicroseconds: Double(sorted[count - 1]) / 1_000.0,
            meanMicroseconds: (sum / Double(count)) / 1_000.0
        )
    }

    private static func percentile(_ p: Double, inSorted sorted: [UInt64]) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let index = max(0, min(sorted.count - 1, Int(ceil(p * Double(sorted.count))) - 1))
        return Double(sorted[index]) / 1_000.0
    }
}
