import Foundation
import Observation

/// Spatial window sizing presets for Apple Vision Pro.
///
/// Presets resize only the local visionOS window scene; the remote KVM resolution is never modified.
public enum VisionWindowPreset: String, CaseIterable, Identifiable, Sendable {
    case fitToVideo
    case compact
    case desktop
    case large
    case cinema

    public static let minWidth: CGFloat = 640
    public static let maxWidth: CGFloat = 3200
    public static let minHeight: CGFloat = 360
    public static let maxHeight: CGFloat = 2400
    public static let defaultFallbackSize = CGSize(width: 1440, height: 810)

    public static let minimumWindowSize = CGSize(width: minWidth, height: minHeight)
    public static let maximumWindowSize = CGSize(width: maxWidth, height: maxHeight)

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .fitToVideo: "Fit to Video"
        case .compact: "Compact"
        case .desktop: "Desktop"
        case .large: "Large"
        case .cinema: "Cinema"
        }
    }

    public var symbol: String {
        switch self {
        case .fitToVideo: "aspectratio"
        case .compact: "rectangle.compress.vertical"
        case .desktop: "macwindow"
        case .large: "rectangle.expand.vertical"
        case .cinema: "tv"
        }
    }

    public var preferredWidth: CGFloat? {
        switch self {
        case .fitToVideo: nil
        case .compact: 1120
        case .desktop: 1440
        case .large: 1920
        case .cinema: 2400
        }
    }

    /// Computes a clamped, finite, positive window size preserving the remote video aspect ratio.
    public func targetSize(current: CGSize, videoSize: CGSize?) -> CGSize {
        let safeCurrent = Self.sanitizedSize(current) ?? Self.defaultFallbackSize
        let aspect = Self.sanitizedAspectRatio(from: videoSize)
            ?? Self.sanitizedAspectRatio(from: safeCurrent)
            ?? (Self.defaultFallbackSize.width / Self.defaultFallbackSize.height)

        var width = Self.clamp(preferredWidth ?? safeCurrent.width, min: Self.minWidth, max: Self.maxWidth)
        var height = width / aspect

        if height > Self.maxHeight {
            height = Self.maxHeight
            width = height * aspect
        } else if height < Self.minHeight {
            height = Self.minHeight
            width = height * aspect
        }

        if width > Self.maxWidth {
            width = Self.maxWidth
            height = width / aspect
        } else if width < Self.minWidth {
            width = Self.minWidth
            height = width / aspect
        }

        return CGSize(
            width: Self.clamp(width, min: Self.minWidth, max: Self.maxWidth),
            height: Self.clamp(height, min: Self.minHeight, max: Self.maxHeight)
        )
    }

    fileprivate static func sanitizedSize(_ size: CGSize?) -> CGSize? {
        guard let size,
              size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else {
            return nil
        }
        return size
    }

    private static func sanitizedAspectRatio(from size: CGSize?) -> CGFloat? {
        guard let valid = sanitizedSize(size) else { return nil }
        let ratio = valid.width / valid.height
        guard ratio.isFinite, ratio > 0 else { return nil }
        return ratio
    }

    private static func clamp(_ value: CGFloat, min lower: CGFloat, max upper: CGFloat) -> CGFloat {
        guard value.isFinite else { return lower }
        return Swift.min(Swift.max(value, lower), upper)
    }
}

@MainActor
protocol VisionWindowScene: AnyObject {
    var windowSize: CGSize { get }
    var isResizingWindow: Bool { get }
    var resizesUniformly: Bool { get }
    func resizeWindow(to size: CGSize, uniform: Bool, onError: @escaping @MainActor (Error) -> Void)
}

@MainActor @Observable
final class VisionWindowGeometryController {
    private static let preferenceKey = "overlook.vision.dynamicScaling"
    private let defaults: UserDefaults
    @ObservationIgnored private weak var scene: (any VisionWindowScene)?
    @ObservationIgnored private var request: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var active = false
    @ObservationIgnored private var pendingPreset: VisionWindowPreset?
    @ObservationIgnored private var submitted = false

    private(set) var currentSize: CGSize = .zero
    private(set) var videoSize: CGSize?
    private(set) var failureMessage: String?
    var isShowingControls = false
    var isDynamic: Bool {
        didSet {
            guard oldValue != isDynamic else { return }
            defaults.set(isDynamic, forKey: Self.preferenceKey)
            schedule()
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isDynamic = defaults.object(forKey: Self.preferenceKey) as? Bool ?? true
    }

    func attach(to scene: (any VisionWindowScene)?) {
        guard self.scene !== scene else { return }
        self.scene = scene
        schedule()
    }

    func setActive(_ active: Bool) {
        guard self.active != active else { return }
        self.active = active
        schedule()
    }

    func updateVideoSize(_ size: CGSize?) {
        let valid = VisionWindowPreset.sanitizedSize(size)
        guard videoSize != valid else { return }
        videoSize = valid
        if isDynamic || pendingPreset != nil { schedule() }
    }

    func windowDidResize(to size: CGSize) {
        guard let valid = VisionWindowPreset.sanitizedSize(size) else { return }
        currentSize = valid
        if scene?.isResizingWindow == true {
            failureMessage = nil
            // A drag supersedes a submitted preset, but not one still waiting to run.
            if submitted { pendingPreset = nil }
            if submitted || (request == nil && isDynamic && videoSize != nil) {
                schedule()
            }
        }
    }

    func apply(_ preset: VisionWindowPreset) {
        pendingPreset = preset
        schedule()
        if scene == nil { failureMessage = "Waiting for the viewer window." }
    }

    private func schedule(retrying: Bool = false) {
        request?.cancel()
        request = nil
        generation += 1
        submitted = false
        failureMessage = nil
        guard active, let scene else { return }
        request = Task { [weak self, weak scene, generation] in
            // Only wait while a change is pending. The final drag event can still
            // report an interactive resize, with no further size events afterward.
            if retrying { try? await Task.sleep(for: .milliseconds(300)) }
            while !Task.isCancelled, scene?.isResizingWindow == true {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard !Task.isCancelled, let self, let scene else { return }
            let current = VisionWindowPreset.sanitizedSize(scene.windowSize) ?? self.currentSize
            let uniform = self.isDynamic && self.videoSize != nil
            let preset = self.pendingPreset ?? .fitToVideo
            let target = (uniform || self.pendingPreset != nil)
                ? preset.targetSize(current: current, videoSize: self.videoSize)
                : current
            self.windowDidResize(to: current)
            if Self.matches(current, target), scene.resizesUniformly == uniform {
                self.pendingPreset = nil
                self.request = nil
                return
            }
            self.submitted = true
            scene.resizeWindow(to: target, uniform: uniform) { [weak self] error in
                guard let self, self.generation == generation else { return }
                if !retrying {
                    self.schedule(retrying: true)
                } else {
                    self.pendingPreset = nil
                    self.failureMessage = error.localizedDescription
                }
            }
            // UIKit has no success callback. Check the actual geometry rather
            // than treating a submitted (or silently constrained) size as applied.
            try? await Task.sleep(for: .milliseconds(900))
            guard !Task.isCancelled else { return }
            self.request = nil
            self.submitted = false
            self.pendingPreset = nil
            self.windowDidResize(to: scene.windowSize)
            if !scene.isResizingWindow, !Self.matches(self.currentSize, target) || scene.resizesUniformly != uniform {
                self.failureMessage = self.failureMessage ?? "visionOS couldn’t apply the requested window size. Try again."
            }
        }
    }

    private static func matches(_ size: CGSize, _ target: CGSize) -> Bool {
        abs(size.width - target.width) <= 1 && abs(size.height - target.height) <= 1
    }
}

#if os(visionOS)
import SwiftUI
import UIKit

extension UIWindowScene: VisionWindowScene {
    var windowSize: CGSize {
        if #available(visionOS 26.0, *) {
            return effectiveGeometry.coordinateSpace.bounds.size
        }
        return (keyWindow ?? windows.first)?.bounds.size ?? .zero
    }

    var isResizingWindow: Bool {
        if #available(visionOS 26.0, *) { return effectiveGeometry.isInteractivelyResizing }
        return false
    }

    var resizesUniformly: Bool { effectiveGeometry.resizingRestrictions == .uniform }

    func resizeWindow(to size: CGSize, uniform: Bool, onError: @escaping @MainActor (Error) -> Void) {
        let preferences = UIWindowScene.GeometryPreferences.Vision(
            size: size,
            minimumSize: VisionWindowPreset.minimumWindowSize,
            maximumSize: VisionWindowPreset.maximumWindowSize,
            resizingRestrictions: uniform ? .uniform : .freeform
        )
        requestGeometryUpdate(preferences, errorHandler: onError)
    }
}

private struct VisionWindowSceneObserver: UIViewRepresentable {
    let onSceneChange: (UIWindowScene?) -> Void

    func makeUIView(context: Context) -> ObservingView {
        let view = ObservingView(frame: .zero)
        view.isHidden = true
        view.isUserInteractionEnabled = false
        view.onSceneChange = onSceneChange
        return view
    }

    func updateUIView(_ uiView: ObservingView, context: Context) {
        uiView.onSceneChange = onSceneChange
        if let scene = uiView.window?.windowScene, uiView.lastReportedScene !== scene {
            uiView.lastReportedScene = scene
            onSceneChange(scene)
        }
    }

    final class ObservingView: UIView {
        var onSceneChange: ((UIWindowScene?) -> Void)?
        weak var lastReportedScene: UIWindowScene?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            let scene = window?.windowScene
            guard scene !== lastReportedScene else { return }
            lastReportedScene = scene
            onSceneChange?(scene)
        }
    }
}

extension View {
    func visionWindowGeometry(controller: VisionWindowGeometryController, videoSize: CGSize?) -> some View {
        background(
            VisionWindowSceneObserver { [weak controller] scene in
                controller?.attach(to: scene)
            }
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
        )
        .onChange(of: videoSize, initial: true) { _, size in
            controller.updateVideoSize(size)
        }
    }
}
#endif
