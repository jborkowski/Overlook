import Observation
import OverlookFoundation

@Observable
@MainActor
final class RecordingInputTransport: InputTransport {
    var isConnected: Bool
    var isConnecting: Bool
    var isStreamStalled: Bool
    private(set) var events: [InputEvent] = []

    init(isConnected: Bool = true, isConnecting: Bool = false, isStreamStalled: Bool = false) {
        self.isConnected = isConnected
        self.isConnecting = isConnecting
        self.isStreamStalled = isStreamStalled
    }

    func sendInputEvent(_ event: InputEvent) {
        events.append(event)
    }

    func clearEvents() {
        events.removeAll()
    }
}
