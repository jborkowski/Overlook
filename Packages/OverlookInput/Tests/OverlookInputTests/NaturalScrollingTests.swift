#if os(macOS)
import Foundation
import OverlookDevice
import OverlookFoundation
import OverlookInput
import Testing

struct NaturalScrollingTests {
    @MainActor
    @Test func momentumPreferenceFollowsTheKVMEndpointAcrossReconnects() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func device(port: Int) -> KVMDevice {
            KVMDevice(id: UUID().uuidString, name: "KVM", host: "test.invalid", port: port,
                      type: .glinetComet, authToken: "", capabilities: [])
        }
        let input = InputManager(scrollingDefaults: defaults)
        input.setKeyboardDevice(device(port: 443))
        input.usesMomentumScrolling = false
        input.setKeyboardDevice(device(port: 8443))
        #expect(input.usesMomentumScrolling)
        let reconnected = InputManager(scrollingDefaults: defaults)
        reconnected.setKeyboardDevice(device(port: 443))
        #expect(!reconnected.usesMomentumScrolling)
        reconnected.usesMomentumScrolling = true
        input.setKeyboardDevice(device(port: 443))
        #expect(input.usesMomentumScrolling)
    }

    @MainActor
    @Test func systemDefaultOverridesResetPersistenceAndCaptureGate() throws {
        let suite = "Overlook.NaturalScrollingTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let transport = RecordingInputTransport()
        let input = InputManager(scrollingDefaults: defaults)
        input.setTransportMode(.webRTC)
        input.setup(with: transport)
        input.isMouseCaptureEnabled = true

        func checkScroll(systemNatural: Bool, expectedX: Double, expectedY: Double) {
            let count = transport.events.count
            // The same wheel motion as reported by AppKit with the system preference off vs. on.
            let sign: CGFloat = systemNatural ? -1 : 1
            input.handleMacMouseScroll(
                deltaX: sign * 2.5,
                deltaY: sign * -8,
                isDirectionInvertedFromDevice: systemNatural,
                timestamp: 42
            )
            #expect(transport.events.count == count + 1)
            let event = transport.events[count]
            #expect(event.type == "mouse-scroll")
            #expect(event.data == [
                "deltaX": .double(expectedX),
                "deltaY": .double(expectedY),
                "timestamp": .double(42),
            ])
        }

        #expect(input.naturalScrollingOverride == nil)
        checkScroll(systemNatural: false, expectedX: 2.5, expectedY: -8)
        checkScroll(systemNatural: true, expectedX: -2.5, expectedY: 8)

        input.usesNaturalScrolling = true
        #expect(InputManager(scrollingDefaults: UserDefaults(suiteName: suite)!).naturalScrollingOverride == true)
        checkScroll(systemNatural: false, expectedX: -2.5, expectedY: 8)
        checkScroll(systemNatural: true, expectedX: -2.5, expectedY: 8)

        input.usesNaturalScrolling = false
        #expect(InputManager(scrollingDefaults: UserDefaults(suiteName: suite)!).naturalScrollingOverride == false)
        checkScroll(systemNatural: false, expectedX: 2.5, expectedY: -8)
        checkScroll(systemNatural: true, expectedX: 2.5, expectedY: -8)

        input.naturalScrollingOverride = nil
        #expect(InputManager(scrollingDefaults: UserDefaults(suiteName: suite)!).naturalScrollingOverride == nil)
        checkScroll(systemNatural: false, expectedX: 2.5, expectedY: -8)
        checkScroll(systemNatural: true, expectedX: -2.5, expectedY: 8)

        input.stopMouseCapture()
        let count = transport.events.count
        input.handleMacMouseScroll(deltaX: 0, deltaY: 8, isDirectionInvertedFromDevice: true)
        #expect(transport.events.count == count)
    }
}
#endif
