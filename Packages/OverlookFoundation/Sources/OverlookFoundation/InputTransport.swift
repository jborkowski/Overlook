import Foundation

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
