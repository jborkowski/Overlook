import Foundation
import OverlookDevice
import OverlookFoundation
import OverlookInput
@testable import OverlookStreaming
@testable import OverlookUI
import Testing

private actor UITestCredentials: DeviceCredentialStoring {
    func read(_ kind: Kind, account: String) -> String? { nil }
    func save(_ value: String, as kind: Kind, account: String) -> Bool { true }
    func delete(_ kind: Kind, account: String) {}
    func accounts(of kind: Kind) -> Set<String> { [] }
}

@Suite
struct AudioPipelineUITests {
    @Test
    @MainActor
    func coordinatorSyncsAudioPreferencesPreservesVideoRecoveryAndResetsOnEndSession() {
        let suite = "Overlook.UIAudioTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let webRTC = WebRTCManager(audioDefaults: defaults, requestMicrophoneAccess: { false })
        let input = InputManager()
        let kvmManager = KVMDeviceManager(deviceDefaults: defaults, credentials: UITestCredentials())
        let recovery = SessionRecovery()
        let power = PowerProfile()
        let context = ViewerSessionCoordinator.Context(
            webRTCManager: webRTC,
            inputManager: input,
            kvmDeviceManager: kvmManager,
            sessionRecovery: recovery,
            powerProfile: power
        )

        let device = kvmManager.saveManualDevice(host: "ui-audio.invalid", port: 443, customName: "UI Audio")
        let coordinator = ViewerSessionCoordinator()

        // Stage preferences before device selection and verify sync persists them to isolated defaults.
        webRTC.audioSettings.update(
            for: nil,
            playback: true,
            microphone: true,
            volume: 0.72,
            preferredInputUID: .some("ui-mic-uid")
        )
        coordinator.syncAudioDevicePreferences(for: device, in: context)

        let saved = ConnectionAudioPreferences.load(for: device, from: defaults)
        #expect(saved == ConnectionAudioPreferences(
            playback: true,
            microphone: true,
            volume: 0.72,
            preferredInputUID: "ui-mic-uid"
        ))

        // Failed audio ICE must not mark the active video session as interrupted.
        webRTC.isConnected = true
        webRTC.hasReceivedVideoFrame = true
        webRTC.isStreamStalled = false
        webRTC.audioTelemetry.audioIceState = "failed"
        let healthySignal = coordinator.recoverySignal(context: context)
        #expect(healthySignal.healthy)
        #expect(!healthySignal.interrupted)
        #expect(!healthySignal.paused)

        // Pausing rendering marks recovery signal paused.
        coordinator.isVideoRenderingPaused = true
        let pausedSignal = coordinator.recoverySignal(context: context)
        #expect(pausedSignal.paused)
        #expect(!pausedSignal.healthy)

        // Stats polling toggles cleanly and endSession resets audio telemetry and polling.
        webRTC.setStatsPollingEnabled(true)
        #expect(webRTC.statsPollingEnabled)

        let statsView = ConnectionStatisticsView(isRenderingPaused: false)
        _ = statsView

        coordinator.isConnected = true
        coordinator.endSession(showConnectionsOverlay: false, context: context)
        #expect(!coordinator.isConnected)
        #expect(!coordinator.isVideoRenderingPaused)
        #expect(!webRTC.statsPollingEnabled)
        #expect(!webRTC.audioEnabled)
        #expect(!webRTC.micEnabled)
        #expect(webRTC.audioTelemetry == AudioPipelineTelemetry())
    }
}
