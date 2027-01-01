import OverlookInput
import Testing

struct MouseMoveRateTests {
    @MainActor
    @Test func constantsAndSetMouseMoveRateUpdateSendInterval() {
        #expect(InputManager.highMouseMoveSendIntervalNs == 8_333_333)
        #expect(InputManager.lowPowerMouseMoveSendIntervalNs == 33_333_333)

        let input = InputManager()
        #expect(input.mouseMoveSendIntervalNs == 8_333_333)

        input.setMouseMoveRate(lowPower: true)
        #expect(input.mouseMoveSendIntervalNs == 33_333_333)

        input.setMouseMoveRate(lowPower: false)
        #expect(input.mouseMoveSendIntervalNs == 8_333_333)
    }
}
