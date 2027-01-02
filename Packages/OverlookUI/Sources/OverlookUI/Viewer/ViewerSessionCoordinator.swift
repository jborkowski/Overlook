import Foundation
import Observation
#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS)
import UIKit
#endif
import OverlookFoundation
import OverlookDevice
import OverlookInput
import OverlookStreaming

@MainActor
@Observable
final class ViewerSessionCoordinator {
    struct Context {
        let webRTCManager: WebRTCManager
        let inputManager: InputManager
        let kvmDeviceManager: KVMDeviceManager
        let sessionRecovery: SessionRecovery
        let powerProfile: PowerProfile
    }

    var deviceChoice: KVMDevice?
    var isConnected = false
    var isATXAvailable = false
    var isReconnecting = false
    var isNoVideoSignal = false
    var isWakingDisplay = false
    @ObservationIgnored private var atxProbeTask: Task<Void, Never>?
    @ObservationIgnored private var atxProbeTaskID: UUID?
    @ObservationIgnored private weak var currentATXClient: GLKVMClient?
    @ObservationIgnored var noSignalMonitorTask: Task<Void, Never>?
    @ObservationIgnored var noSignalMonitorTaskID: UUID?
    @ObservationIgnored var wakeDisplayTask: Task<Void, Never>?
    @ObservationIgnored var wakeDisplayTaskID: UUID?
    @ObservationIgnored var didAutoWakeForCurrentSession = false

    var passwordPrompt: PasswordPrompt?
    var pendingPassword = ""
    var pendingTwoFactorCode = ""
    var pendingRememberPassword = false
    var connectionErrorMessage: String?
    var pendingCertificateChange: PendingCertificateChange?

    var showingConnections = false
    var didAutoOpenConnections = false
    var pendingAutoOpenConnections = false

    var isVideoRenderingPaused = false

    #if os(iOS) || os(visionOS)
    var isSuspended = false
    #else
    var isSystemSleeping = false
    @ObservationIgnored var backgroundPauseTask: Task<Void, Never>?
    private static let backgroundStreamPauseDelay: Duration = .seconds(30)

    var isSuspended: Bool { isSystemSleeping }
    #endif

    func syncAudioDevicePreferences(for device: KVMDevice?, in context: Context) {
        context.webRTCManager.selectAudioDevice(device)
        #if os(iOS) || os(visionOS)
        let preferredInputUID = device.flatMap { context.webRTCManager.audioPreferences(for: $0).preferredInputUID }
        context.webRTCManager.applyAudioDeviceSelection(
            inputUID: preferredInputUID,
            outputUID: nil,
            preferNonBluetoothMic: context.webRTCManager.preferNonBluetoothMicWhenBluetoothOutputActive
        )
        #endif
    }

    func selectedDevice(in context: Context) -> KVMDevice? {
        KVMDevice.selection(in: context.kvmDeviceManager.availableDevices, preferring: deviceChoice)
    }

    func connectToDevice(
        _ device: KVMDevice,
        password: String? = nil,
        twoFactorCode: String? = nil,
        rememberPassword: Bool? = nil,
        context: Context,
        onHideOverlaysForMobile: () -> Void = {}
    ) {
        guard let attempt = context.kvmDeviceManager.beginConnectionAttempt() else { return }
        clearNoVideoSignalState()
        resetATXAvailability()
        didAutoWakeForCurrentSession = false
        #if os(iOS) || os(visionOS)
        showingConnections = false
        onHideOverlaysForMobile()
        #endif
        Task { @MainActor in
            defer { context.kvmDeviceManager.endConnectionAttempt(attempt) }
            do {
                let connectedDevice = try await context.kvmDeviceManager.connectToDevice(
                    device, attempt: attempt, password: password, twoFactorCode: twoFactorCode,
                    rememberPassword: rememberPassword)
                guard context.kvmDeviceManager.isCurrentAttempt(attempt) else { return }
                deviceChoice = connectedDevice
                isConnected = true
                showingConnections = false
                refreshATXAvailability(context: context)

                do {
                    try await context.kvmDeviceManager.finishConnection(to: connectedDevice, attempt: attempt, prepareInput: { client in
                        #if os(iOS) || os(visionOS)
                        guard !self.isSuspended else { return }
                        #endif
                        context.inputManager.setGLKVMClient(client)
                        context.inputManager.setKeyboardDevice(connectedDevice)
                        #if os(macOS)
                        context.inputManager.startFullInputCapture()
                        #endif
                    }) {
                        guard !self.isSuspended else { return }
                        let client = context.kvmDeviceManager.glkvmClient
                        let turn = try? await client?.getTurnCredentials()
                        guard context.kvmDeviceManager.isCurrentAttempt(attempt),
                              context.kvmDeviceManager.glkvmClient === client, !self.isSuspended else { return }
                        // A re-login can still have the previous WebRTC session.
                        context.webRTCManager.disconnect()
                        self.syncAudioDevicePreferences(for: connectedDevice, in: context)
                        try await context.webRTCManager.connect(to: connectedDevice, turnCredentials: turn)
                    }
                } catch let mismatch as DeviceCertificateMismatch {
                    throw mismatch
                } catch {
                    guard context.kvmDeviceManager.isCurrentAttempt(attempt), !(error is CancellationError) else { return }
                    print("WebRTC connect failed (API is still connected): \(error)")
                }
            } catch let mismatch as DeviceCertificateMismatch {
                guard context.kvmDeviceManager.isCurrentAttempt(attempt) else { return }
                if let connected = context.kvmDeviceManager.connectedDevice, mismatch.concerns(connected) {
                    endSession(context: context)
                }
                pendingCertificateChange = PendingCertificateChange(
                    device: device, password: password,
                    twoFactorCode: twoFactorCode, rememberPassword: rememberPassword, mismatch: mismatch)
            } catch {
                guard context.kvmDeviceManager.isCurrentAttempt(attempt), !(error is CancellationError) else { return }
                if let kvmError = error as? KVMError, kvmError.promptsForPassword {
                    // Prefill only. The password is sent when the user clicks Connect.
                    let savedPassword = kvmError == .passwordRejected ? nil : await context.kvmDeviceManager.savedPassword(for: device)
                    guard context.kvmDeviceManager.isCurrentAttempt(attempt) else { return }
                    // With 2FA, keep what was typed: the code may be what was missing or wrong.
                    pendingPassword = (kvmError.needsTwoFactorCode ? password : nil) ?? savedPassword ?? ""
                    pendingTwoFactorCode = ""
                    pendingRememberPassword = rememberPassword ?? context.kvmDeviceManager.hasSavedPassword(for: device)
                    passwordPrompt = PasswordPrompt(
                        device: device,
                        message: kvmError.passwordPromptMessage(for: device, prefilled: password == nil && savedPassword != nil),
                        needsTwoFactorCode: kvmError.needsTwoFactorCode)
                } else {
                    print("Failed to connect: \(error)")
                    isConnected = false
                    resetATXAvailability()
                    connectionErrorMessage = String(describing: error)
                }
            }
        }
    }

    func recoverySignal(context: Context) -> SessionRecovery.Signal {
        let session = context.kvmDeviceManager.glkvmClient.map(ObjectIdentifier.init)
        if isSuspended || isVideoRenderingPaused || context.webRTCManager.isStreamPausedForBackground {
            return .init(session: session, healthy: false, interrupted: false, paused: true)
        }
        if isNoVideoSignal && context.webRTCManager.isConnected &&
            !context.webRTCManager.signalingLost && !context.inputManager.isGLKVMWebSocketLost {
            return .init(session: session, healthy: false, interrupted: false, paused: true)
        }
        let healthy = context.webRTCManager.isConnected && context.webRTCManager.hasReceivedVideoFrame &&
            !context.webRTCManager.isStreamStalled &&
            !context.inputManager.isGLKVMWebSocketLost && !context.webRTCManager.signalingLost
        let lost = context.webRTCManager.isStreamStalled || context.inputManager.isGLKVMWebSocketLost ||
            (context.webRTCManager.hasEverConnectedToStream && !context.webRTCManager.isConnected) ||
            context.webRTCManager.signalingLost || context.webRTCManager.connectFailureMessage != nil
        return .init(
            session: session,
            healthy: healthy,
            interrupted: lost && !isReconnecting && !context.kvmDeviceManager.isStartingConnection
        )
    }

    private func hasLiveVideo(in context: Context) -> Bool {
        context.webRTCManager.hasReceivedVideoFrame && !context.webRTCManager.isStreamStalled
    }

    func clearNoVideoSignalState() {
        noSignalMonitorTask?.cancel()
        noSignalMonitorTask = nil
        noSignalMonitorTaskID = nil
        wakeDisplayTask?.cancel()
        wakeDisplayTask = nil
        wakeDisplayTaskID = nil
        isNoVideoSignal = false
        isWakingDisplay = false
    }

    func syncVideoSignalMonitoring(context: Context) {
        if hasLiveVideo(in: context) {
            clearNoVideoSignalState()
            didAutoWakeForCurrentSession = false
            return
        }
        guard isConnected,
              !isSuspended,
              !isVideoRenderingPaused,
              !context.webRTCManager.isStreamPausedForBackground,
              context.webRTCManager.isConnected,
              !context.webRTCManager.signalingLost,
              !context.inputManager.isGLKVMWebSocketLost,
              let client = context.kvmDeviceManager.glkvmClient,
              let device = context.kvmDeviceManager.connectedDevice else {
            noSignalMonitorTask?.cancel()
            noSignalMonitorTask = nil
            noSignalMonitorTaskID = nil
            if !isConnected {
                wakeDisplayTask?.cancel()
                wakeDisplayTask = nil
                wakeDisplayTaskID = nil
                isNoVideoSignal = false
                isWakingDisplay = false
            }
            return
        }
        guard noSignalMonitorTask == nil else { return }
        let taskID = UUID()
        noSignalMonitorTaskID = taskID
        noSignalMonitorTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.noSignalMonitorTaskID == taskID {
                    self.noSignalMonitorTask = nil
                    self.noSignalMonitorTaskID = nil
                }
            }
            if !context.webRTCManager.isStreamStalled {
                try? await Task.sleep(for: .milliseconds(1500))
            }
            while let self,
                  !Task.isCancelled,
                  !self.isSuspended,
                  !self.isVideoRenderingPaused,
                  context.kvmDeviceManager.glkvmClient === client,
                  !self.hasLiveVideo(in: context),
                  context.webRTCManager.isConnected,
                  !context.webRTCManager.signalingLost,
                  !context.inputManager.isGLKVMWebSocketLost {
                let state = try? await client.getStreamerState()
                guard !Task.isCancelled,
                      !self.isSuspended,
                      !self.isVideoRenderingPaused,
                      context.kvmDeviceManager.glkvmClient === client,
                      !self.hasLiveVideo(in: context) else {
                    return
                }
                if state?.hasNoVideoSignal == true {
                    self.isNoVideoSignal = true
                    context.sessionRecovery.stop()
                    if !context.webRTCManager.hasReceivedVideoFrame &&
                        !self.didAutoWakeForCurrentSession &&
                        !context.inputManager.isViewOnly {
                        self.didAutoWakeForCurrentSession = true
                        self.isWakingDisplay = true
                        _ = await context.inputManager.sendWakeDisplay()
                        self.isWakingDisplay = false
                        guard !Task.isCancelled else { return }
                        try? await Task.sleep(for: .seconds(1))
                    } else {
                        try? await Task.sleep(for: .milliseconds(2500))
                    }
                } else if self.isNoVideoSignal && state?.hasNoVideoSignal == false {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled,
                          !self.isSuspended,
                          !self.isVideoRenderingPaused,
                          context.kvmDeviceManager.glkvmClient === client else {
                        return
                    }
                    if !self.hasLiveVideo(in: context) {
                        self.isNoVideoSignal = false
                        let turn = try? await client.getTurnCredentials()
                        guard !Task.isCancelled,
                              !self.isSuspended,
                              context.kvmDeviceManager.glkvmClient === client else {
                            return
                        }
                        await context.webRTCManager.reconnect(to: device, turnCredentials: turn)
                    }
                    return
                } else {
                    return
                }
            }
        }
    }

    func wakeDisplay(context: Context) {
        guard !isWakingDisplay,
              !context.inputManager.isViewOnly,
              let client = context.kvmDeviceManager.glkvmClient,
              let device = context.kvmDeviceManager.connectedDevice else { return }
        let taskID = UUID()
        wakeDisplayTaskID = taskID
        isWakingDisplay = true
        didAutoWakeForCurrentSession = true
        wakeDisplayTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.wakeDisplayTaskID == taskID {
                    self.wakeDisplayTask = nil
                    self.wakeDisplayTaskID = nil
                    self.isWakingDisplay = false
                }
            }
            _ = await context.inputManager.sendWakeDisplay()
            for _ in 0..<4 {
                guard let self,
                      !Task.isCancelled,
                      !self.isSuspended,
                      context.kvmDeviceManager.glkvmClient === client,
                      !self.hasLiveVideo(in: context) else {
                    return
                }
                try? await Task.sleep(for: .milliseconds(750))
                guard !Task.isCancelled,
                      !self.isSuspended,
                      context.kvmDeviceManager.glkvmClient === client,
                      !self.hasLiveVideo(in: context) else {
                    return
                }
                let state = try? await client.getStreamerState()
                if state?.hasNoVideoSignal == false {
                    try? await Task.sleep(for: .milliseconds(750))
                    guard !Task.isCancelled,
                          !self.isSuspended,
                          context.kvmDeviceManager.glkvmClient === client else {
                        return
                    }
                    if !self.hasLiveVideo(in: context) {
                        self.isNoVideoSignal = false
                        let turn = try? await client.getTurnCredentials()
                        guard !Task.isCancelled,
                              !self.isSuspended,
                              context.kvmDeviceManager.glkvmClient === client else {
                            return
                        }
                        await context.webRTCManager.reconnect(to: device, turnCredentials: turn)
                    }
                    return
                }
            }
        }
    }

    func recoverSession(device: KVMDevice?, client: GLKVMClient?, context: Context) async -> SessionRecovery.Result {
        guard let device, let client else { return .retry }
        func current() -> Bool {
            !Task.isCancelled && !isSuspended && context.kvmDeviceManager.glkvmClient === client && context.kvmDeviceManager.connectedDevice?.id == device.id
        }
        guard current(), !context.kvmDeviceManager.isStartingConnection, !isReconnecting else { return .retry }
        do {
            try await client.authCheck()
        } catch GLKVMClient.ClientError.httpError(let status, _) where status == 401 || status == 403 {
            return .attention("Your session expired. Choose Reconnect to sign in.")
        } catch is DeviceCertificateMismatch {
            return .attention("The KVM certificate changed. Choose Reconnect to review it.")
        } catch {
            return .retry
        }
        guard current() else { return .retry }
        refreshATXAvailability(context: context)
        if !context.webRTCManager.hasReceivedVideoFrame || context.webRTCManager.isStreamStalled {
            if (try? await client.getStreamerState())?.hasNoVideoSignal == true {
                guard current() else { return .retry }
                isNoVideoSignal = true
                syncVideoSignalMonitoring(context: context)
                return .negotiating
            }
        }
        await context.inputManager.reconnectGLKVMWebSocket()
        guard current() else { return .retry }
        let turn = try? await client.getTurnCredentials()
        guard current() else { return .retry }
        syncAudioDevicePreferences(for: device, in: context)
        await context.webRTCManager.reconnect(to: device, turnCredentials: turn)
        return .negotiating
    }

    /// Rebuilds the device WebSocket (input, and what keeps the streamer running) and the
    /// WebRTC session. If the device no longer accepts the session token, e.g. after kvmd
    /// restarted, it goes through the normal connect path instead, which asks for the password.
    func reconnectToConnectedDevice(resuming: Bool = false, context: Context) {
        guard !isSuspended,
              !context.kvmDeviceManager.isStartingConnection,
              !isReconnecting,
              let device = context.kvmDeviceManager.connectedDevice else { return }
        clearNoVideoSignalState()
        if resuming {
            didAutoWakeForCurrentSession = false
        }
        let client = context.kvmDeviceManager.glkvmClient
        if resuming, let client {
            context.sessionRecovery.prepareForResume(session: ObjectIdentifier(client))
        } else {
            context.sessionRecovery.stop()
        }
        isReconnecting = true
        Task { @MainActor in
            defer {
                if client === context.kvmDeviceManager.glkvmClient {
                    isReconnecting = false
                }
            }
            let rejected = if let client { await isSessionRejected(by: client) } else { false }
            guard !isSuspended, client === context.kvmDeviceManager.glkvmClient else { return }
            if rejected {
                connectToDevice(device, context: context)
                return
            }
            refreshATXAvailability(context: context)
            if resuming {
                context.inputManager.setGLKVMClient(client)
            } else {
                await context.inputManager.reconnectGLKVMWebSocket()
            }
            guard !isSuspended, client === context.kvmDeviceManager.glkvmClient else { return }
            let turn = try? await client?.getTurnCredentials()
            guard !isSuspended, client === context.kvmDeviceManager.glkvmClient else { return }
            syncAudioDevicePreferences(for: device, in: context)
            await context.webRTCManager.reconnect(to: device, turnCredentials: turn)
        }
    }

    /// True only if the device answered and refused the token, or presented a changed
    /// certificate (the connect path then shows the certificate warning). Other failures, such
    /// as the device still restarting, are left to the reconnect to report.
    func isSessionRejected(by client: GLKVMClient) async -> Bool {
        do {
            try await client.authCheck()
            return false
        } catch GLKVMClient.ClientError.httpError(let statusCode, _) {
            return statusCode == 401 || statusCode == 403
        } catch is DeviceCertificateMismatch {
            return true
        } catch {
            return false
        }
    }

    func syncKVMStreamerThrottle(_ shouldThrottle: Bool, context: Context) {
        guard !isSuspended, let client = context.kvmDeviceManager.glkvmClient else { return }
        let clientID = ObjectIdentifier(client)
        let isCurrent: () -> Bool = { [weak self] in
            guard let self else { return false }
            return !self.isSuspended && context.kvmDeviceManager.glkvmClient === client
        }
        if shouldThrottle {
            Task {
                await context.powerProfile.applyKVMThrottleIfNeeded(
                    session: clientID,
                    isCurrent: isCurrent,
                    readState: {
                        let state = try await client.getStreamerState()
                        return PowerProfile.StreamerThrottleSnapshot(
                            desiredFps: state.params?.desiredFps ?? 60,
                            h264Bitrate: state.params?.h264Bitrate ?? 2000
                        )
                    },
                    applyParams: { try await client.setStreamerParams($0) }
                )
            }
        } else {
            Task {
                guard isCurrent() else { return }
                await context.powerProfile.restoreKVMThrottleIfNeeded(
                    session: clientID,
                    isCurrent: { context.kvmDeviceManager.glkvmClient === client },
                    applyParams: { try await client.setStreamerParams($0) }
                )
            }
        }
    }

    func endSession(
        showConnectionsOverlay: Bool = true,
        context: Context,
        onShowConnections: (() -> Void)? = nil,
        onResetMobileUI: () -> Void = {}
    ) {
        context.sessionRecovery.stop()
        clearNoVideoSignalState()
        resetATXAvailability()
        didAutoWakeForCurrentSession = false
        isReconnecting = false
        #if os(macOS)
        backgroundPauseTask?.cancel()
        backgroundPauseTask = nil
        #else
        onResetMobileUI()
        #endif
        context.powerProfile.setActiveStream(false)
        context.webRTCManager.setStatsPollingEnabled(false)
        isVideoRenderingPaused = false
        context.webRTCManager.setVideoRenderingPaused(false)
        context.webRTCManager.disconnect(endingSession: true)

        let client = context.kvmDeviceManager.glkvmClient
        let restoreSnapshot = client.flatMap { context.powerProfile.takeThrottleSnapshot(for: ObjectIdentifier($0)) }
        Task {
            if let client, let restoreSnapshot {
                try? await client.setStreamerParams(PowerProfile.restoreParams(for: restoreSnapshot))
            }
            try? await client?.setHidConnected(false)
        }

        isConnected = false
        context.kvmDeviceManager.disconnectFromDevice()
        context.inputManager.setGLKVMClient(nil)
        context.inputManager.setKeyboardDevice(nil)
        context.inputManager.stopFullInputCapture()
        if showConnectionsOverlay {
            onShowConnections?()
        } else {
            showingConnections = false
        }
    }

    #if os(macOS)
    func updateVideoRenderingPause(shouldPause: Bool, context: Context) {
        if isVideoRenderingPaused != shouldPause {
            isVideoRenderingPaused = shouldPause
        }
        context.webRTCManager.setVideoRenderingPaused(shouldPause)
        context.powerProfile.setActiveStream(isConnected && !shouldPause)

        if isConnected && shouldPause {
            if !context.webRTCManager.isStreamPausedForBackground && backgroundPauseTask == nil {
                backgroundPauseTask = Task { @MainActor in
                    try? await Task.sleep(for: Self.backgroundStreamPauseDelay, tolerance: .seconds(5))
                    guard !Task.isCancelled, isConnected, isVideoRenderingPaused, !context.webRTCManager.isStreamPausedForBackground else { return }
                    backgroundPauseTask = nil
                    await pauseStreamForBackground(context: context)
                }
            }
        } else {
            backgroundPauseTask?.cancel()
            backgroundPauseTask = nil
            if isConnected && !shouldPause && context.webRTCManager.isStreamPausedForBackground {
                Task { @MainActor in
                    await resumeStreamFromBackground(context: context)
                }
            }
        }
    }

    func pauseStreamForBackground(context: Context) async {
        await context.webRTCManager.pauseStreamForBackground()
        await context.inputManager.setStreamRequested(false)
    }

    func resumeStreamFromBackground(context: Context) async {
        guard isConnected,
              !context.kvmDeviceManager.isStartingConnection,
              !isReconnecting,
              let device = context.kvmDeviceManager.connectedDevice else { return }
        let client = context.kvmDeviceManager.glkvmClient
        if let client, await isSessionRejected(by: client) {
            connectToDevice(device, context: context)
            return
        }
        guard isConnected,
              !isSuspended,
              context.kvmDeviceManager.glkvmClient === client,
              context.kvmDeviceManager.connectedDevice?.id == device.id else { return }
        refreshATXAvailability(context: context)
        await context.inputManager.setStreamRequested(true)
        let turn = try? await context.kvmDeviceManager.glkvmClient?.getTurnCredentials()
        guard isConnected, context.kvmDeviceManager.connectedDevice?.id == device.id else { return }
        await context.webRTCManager.resumeStreamFromBackground(turnCredentials: turn)
    }

    func reconcileSessionOnResume(context: Context) {
        guard isConnected,
              !context.kvmDeviceManager.isStartingConnection,
              !isReconnecting,
              !isVideoRenderingPaused else { return }
        if context.webRTCManager.isStreamPausedForBackground {
            Task { @MainActor in
                await resumeStreamFromBackground(context: context)
            }
            return
        }
        if context.webRTCManager.signalingLost ||
            context.webRTCManager.isStreamStalled ||
            context.inputManager.isGLKVMWebSocketLost ||
            (!context.webRTCManager.isConnected && !context.webRTCManager.isConnecting) {
            reconnectToConnectedDevice(context: context)
        }
    }
    #endif

    func refreshATXAvailability(context: Context) {
        atxProbeTask?.cancel()
        atxProbeTask = nil
        atxProbeTaskID = nil

        guard isConnected, let client = context.kvmDeviceManager.glkvmClient else {
            currentATXClient = nil
            isATXAvailable = false
            return
        }

        currentATXClient = client
        let taskID = UUID()
        atxProbeTaskID = taskID
        atxProbeTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.atxProbeTaskID == taskID {
                    self.atxProbeTask = nil
                    self.atxProbeTaskID = nil
                }
            }
            let state = try? await client.getAtxState()
            guard let self,
                  !Task.isCancelled,
                  self.isConnected,
                  context.kvmDeviceManager.glkvmClient === client else {
                return
            }
            self.currentATXClient = client
            self.isATXAvailable = (state?.isBoardAvailable == true)
        }
    }

    func updateATXAvailability(from state: ATXState?, for client: GLKVMClient?) {
        atxProbeTask?.cancel()
        atxProbeTask = nil
        atxProbeTaskID = nil

        guard isConnected, let client else {
            currentATXClient = nil
            isATXAvailable = false
            return
        }
        if let currentATXClient, currentATXClient !== client {
            return
        }
        currentATXClient = client
        isATXAvailable = (state?.isBoardAvailable == true)
    }

    private func resetATXAvailability() {
        atxProbeTask?.cancel()
        atxProbeTask = nil
        atxProbeTaskID = nil
        currentATXClient = nil
        isATXAvailable = false
    }
}
