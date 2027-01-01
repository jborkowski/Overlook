import Foundation
#if os(macOS)
import IOKit.ps
#else
import UIKit
#endif
import Observation

/// Tracks power, thermal, and battery state and exposes power-saving policy.
@MainActor
@Observable
final class PowerProfile {
    static let throttleKVMKey = "overlook.power.throttleKVMOnLowPower"

    struct StreamerThrottleSnapshot: Equatable, Sendable {
        let desiredFps: Int
        let h264Bitrate: Int
    }

    private(set) var isLowPowerModeEnabled: Bool
    private(set) var thermalState: ProcessInfo.ThermalState
    private(set) var isOnBattery: Bool
    private(set) var appliedThrottleSnapshot: StreamerThrottleSnapshot?

    var throttleKVMOnLowPower: Bool {
        didSet {
            defaults.set(throttleKVMOnLowPower, forKey: Self.throttleKVMKey)
        }
    }

    var isConstrained: Bool {
        isLowPowerModeEnabled || thermalState == .serious || thermalState == .critical
    }

    var reduceVisualEffects: Bool { isConstrained }
    var statsPollInterval: TimeInterval { isConstrained ? 5.0 : 2.0 }
    var prefersLowPowerMouseRate: Bool { isOnBattery || isConstrained }
    var shouldThrottleKVM: Bool { throttleKVMOnLowPower && isConstrained }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var notificationTokens: [NSObjectProtocol] = []
    #if os(macOS)
    @ObservationIgnored private var powerSourceRunLoopSource: CFRunLoopSource?
    @ObservationIgnored private var streamActivityToken: NSObjectProtocol?
    var isStreamActivityActive: Bool { streamActivityToken != nil }
    #endif

    init(defaults: UserDefaults = .standard, observeSystem: Bool = true) {
        self.defaults = defaults
        self.isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        self.thermalState = ProcessInfo.processInfo.thermalState
        self.isOnBattery = Self.currentIsOnBattery()
        self.throttleKVMOnLowPower = defaults.bool(forKey: Self.throttleKVMKey)
        if observeSystem {
            registerObservers()
        }
    }

    isolated deinit {
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
        #if os(macOS)
        if let source = powerSourceRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let token = streamActivityToken {
            ProcessInfo.processInfo.endActivity(token)
        }
        #endif
    }

    static func currentIsOnBattery() -> Bool {
        #if os(macOS)
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sourceType = IOPSGetProvidingPowerSourceType(snapshot)?.takeRetainedValue() as String? else {
            return false
        }
        return sourceType == kIOPMBatteryPowerKey
        #else
        let state = UIDevice.current.batteryState
        return state == .unplugged || state == .unknown
        #endif
    }

    func setActiveStream(_ active: Bool) {
        #if os(macOS)
        if active {
            guard streamActivityToken == nil else { return }
            streamActivityToken = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Active KVM video stream"
            )
        } else if let token = streamActivityToken {
            ProcessInfo.processInfo.endActivity(token)
            streamActivityToken = nil
        }
        #else
        UIDevice.current.isBatteryMonitoringEnabled = active
        refreshBatteryState()
        #endif
    }

    static func throttledParams(
        currentFps: Int,
        currentBitrate: Int,
        thermalState: ProcessInfo.ThermalState,
        lowPower: Bool
    ) -> [String: String]? {
        let targetFps: Int
        let targetBitrate: Int
        if thermalState == .critical {
            targetFps = min(currentFps, 15)
            targetBitrate = min(currentBitrate, 1000)
        } else if lowPower || thermalState == .serious {
            targetFps = min(currentFps, 30)
            targetBitrate = min(currentBitrate, 2000)
        } else {
            return nil
        }

        var params: [String: String] = [:]
        if targetFps < currentFps {
            params["desired_fps"] = String(targetFps)
        }
        if targetBitrate < currentBitrate {
            params["h264_bitrate"] = String(targetBitrate)
        }
        return params.isEmpty ? nil : params
    }

    static func restoreParams(for snapshot: StreamerThrottleSnapshot) -> [String: String] {
        [
            "desired_fps": String(snapshot.desiredFps),
            "h264_bitrate": String(snapshot.h264Bitrate),
        ]
    }

    /// Snapshots original stream settings once before applying power/thermal caps.
    func applyKVMThrottleIfNeeded(
        readState: () async throws -> StreamerThrottleSnapshot,
        applyParams: ([String: String]) async throws -> Void
    ) async {
        guard shouldThrottleKVM,
              let current = try? await readState(),
              shouldThrottleKVM,
              let params = Self.throttledParams(
                  currentFps: current.desiredFps,
                  currentBitrate: current.h264Bitrate,
                  thermalState: thermalState,
                  lowPower: isLowPowerModeEnabled
              ) else { return }

        let createdSnapshot = appliedThrottleSnapshot == nil
        if createdSnapshot {
            appliedThrottleSnapshot = current
        }
        do {
            try await applyParams(params)
        } catch {
            if createdSnapshot {
                appliedThrottleSnapshot = nil
            }
        }
    }

    func restoreKVMThrottleIfNeeded(
        applyParams: ([String: String]) async throws -> Void
    ) async {
        guard let snapshot = appliedThrottleSnapshot else { return }
        try? await applyParams(Self.restoreParams(for: snapshot))
        appliedThrottleSnapshot = nil
    }

    func setStateForTesting(
        lowPower: Bool,
        thermalState: ProcessInfo.ThermalState,
        onBattery: Bool
    ) {
        isLowPowerModeEnabled = lowPower
        self.thermalState = thermalState
        isOnBattery = onBattery
    }

    private func registerObservers() {
        let names: [Notification.Name] = [
            .NSProcessInfoPowerStateDidChange,
            ProcessInfo.thermalStateDidChangeNotification,
        ]
        for name in names {
            let token = NotificationCenter.default.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.refreshSystemState()
                }
            }
            notificationTokens.append(token)
        }

        #if os(macOS)
        let context = Unmanaged.passUnretained(self).toOpaque()
        // Unregistered in isolated deinit on the main actor before self can deallocate.
        if let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let profile = Unmanaged<PowerProfile>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated {
                profile.refreshBatteryState()
            }
        }, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            powerSourceRunLoopSource = source
        }
        #else
        let token = NotificationCenter.default.addObserver(
            forName: UIDevice.batteryStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshBatteryState() }
        }
        notificationTokens.append(token)
        #endif
    }

    private func refreshSystemState() {
        isLowPowerModeEnabled = ProcessInfo.processInfo.isLowPowerModeEnabled
        thermalState = ProcessInfo.processInfo.thermalState
    }

    private func refreshBatteryState() {
        isOnBattery = Self.currentIsOnBattery()
    }
}
