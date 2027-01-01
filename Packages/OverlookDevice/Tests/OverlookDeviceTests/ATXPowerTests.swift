import Foundation
import OverlookFoundation
import Testing

/// A fake board records local values only. No session, network or live power commands.
@Suite
struct ATXPowerTests {
    static func decode(_ json: String) throws -> ATXState {
        try JSONDecoder().decode(ATXState.self, from: Data(json.utf8))
    }

    @MainActor
    @Test func atxControlsAndStateTransitions() async throws {
        let on = try Self.decode(#"{"enabled":true,"busy":false,"power":"on","leds":{"power":false}}"#)
        let off = try Self.decode(#"{"enabled":true,"busy":false,"power":"off","leds":{"power":true}}"#)
        let disabled = try Self.decode(#"{"enabled":false,"busy":false,"power":"off"}"#)
        let busy = try Self.decode(#"{"enabled":true,"busy":true,"power":"on"}"#)
        let unknown = try Self.decode(#"{"enabled":true,"busy":false,"power":"unknown","leds":{"power":false}}"#)
        let led = try Self.decode(#"{"enabled":true,"busy":false,"leds":{"power":true}}"#)
        #expect(on.poweredOn == true && off.poweredOn == false && led.poweredOn == true)
        #expect(unknown.poweredOn == nil && disabled.poweredOn == nil)
        #expect((try? Self.decode(#"{"enabled":true}"#)) == nil)
        #expect(ATXButton.allCases.map(\.rawValue) == ["power", "reset", "power_long"])
        // A live login screen can coexist with either form of "off" in the API.
        let ledOff = try Self.decode(#"{"enabled":true,"busy":false,"leds":{"power":false}}"#)
        let boolOff = try Self.decode(#"{"enabled":true,"busy":false,"power":false}"#)
        for value in [on, off, ledOff, boolOff, unknown] {
            var commands: [ATXButton] = []
            let idle = ATXPower(target: "Simulated PC", read: { value },
                                press: { commands.append($0) }, isCurrent: { true }, pause: { _ in })
            #expect(!idle.buttonsEnabled)
            await idle.refresh()
            #expect(idle.buttonsEnabled && commands.isEmpty)
            for button in ATXButton.allCases { await idle.pressButton(button) }
            #expect(commands == ATXButton.allCases && idle.buttonsEnabled)
        }

        var current = true
        var reading = on
        var reads = 0
        var sent: [ATXButton] = []
        var failRead = false
        var failPress = false
        var disconnectDuringRead = false
        var onPress: (() async -> Void)?
        var pauses: [Duration] = []
        var afterPause: (() -> Void)?
        let model = ATXPower(target: "Test PC", read: {
            reads += 1
            if failRead { throw ATXError.rejected }
            if disconnectDuringRead { current = false }
            return reading
        }, press: { button in
            sent.append(button)
            await onPress?()
            if failPress { throw ATXError.rejected }
        }, isCurrent: { current }, pause: { duration in
            pauses.append(duration)
            afterPause?()
        })

        await model.pressButton(.reset)
        #expect(reads == 0 && sent.isEmpty)
        for value in [disabled, busy] {
            reading = value
            await model.refresh()
            for button in ATXButton.allCases {
                #expect(!model.buttonsEnabled)
                await model.pressButton(button)
            }
        }
        #expect(sent.isEmpty)

        reading = on
        await model.refresh()
        #expect(model.buttonsEnabled && sent.isEmpty)
        reading = off
        await model.pressButton(.power)
        #expect(sent.isEmpty && model.state == off)
        #expect(model.buttonsEnabled)

        reading = on
        await model.refresh()
        disconnectDuringRead = true
        await model.pressButton(.power)
        #expect(sent.isEmpty && !model.active)
        disconnectDuringRead = false
        current = true
        failRead = true
        await model.pressButton(.power)
        #expect(sent.isEmpty && model.state == nil)
        failRead = false
        await model.refresh()
        onPress = {
            #expect(!model.buttonsEnabled && model.working)
            await model.pressButton(.power)
        }
        for button in ATXButton.allCases {
            await model.pressButton(button)
        }
        #expect(sent == [.power, .reset, .powerLong])
        #expect(pauses == [.milliseconds(900), .milliseconds(900), .milliseconds(6700)])
        #expect(model.message?.contains("accepted") == true)
        onPress = nil
        pauses = []
        afterPause = { reading = pauses.count == 1 ? busy : off }
        await model.pressButton(.power)
        #expect(pauses == [.milliseconds(900), .seconds(1)])
        #expect(sent.count == 4 && model.state == off && model.buttonsEnabled)
        afterPause = nil
        reading = on
        await model.refresh()
        failPress = true
        await model.pressButton(.reset)
        await model.pressButton(.reset)
        #expect(sent.count == 5 && model.state == nil && model.message?.contains("rejected") == true)
        await model.refresh()
        model.close()
        await model.pressButton(.power)
        #expect(sent.count == 5 && !model.active)
        var lateReads = 0
        var live = true
        let disconnected = ATXPower(target: "Test", read: {
            lateReads += 1
            return on
        }, press: { _ in }, isCurrent: { live }, pause: { _ in live = false })
        await disconnected.refresh()
        await disconnected.pressButton(.reset)
        #expect(!disconnected.active && lateReads == 2)

        var attempts = 0
        let lost = ATXPower(target: "Test", read: { on }, press: { _ in
            attempts += 1
            throw URLError(.timedOut)
        }, isCurrent: { true })
        await lost.refresh()
        await lost.pressButton(.reset)
        await lost.pressButton(.reset)
        #expect(attempts == 1 && lost.state == nil && lost.message?.contains("No confirmation") == true)
    }
}
