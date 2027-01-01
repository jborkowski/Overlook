#if os(visionOS)
import CoreGraphics
import SwiftUI
import UIKit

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

    private static func sanitizedSize(_ size: CGSize?) -> CGSize? {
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

/// Manages spatial window scene sizing and one-shot initial aspect fitting on visionOS.
@MainActor
public final class VisionWindowGeometryController {
    private weak var windowScene: UIWindowScene?
    private var currentVideoSize: CGSize?
    private var didAutoFitInitialVideo = false
    private var autoFitGeneration: UInt64 = 0
    private var pendingAutoFitWorkItem: DispatchWorkItem?

    public init() {}

    public func attach(to scene: UIWindowScene?) {
        guard windowScene !== scene else { return }
        cancelPendingAutoFit()
        windowScene = scene
        attemptInitialAutoFitIfNeeded()
    }

    public func updateVideoSize(_ size: CGSize?) {
        guard let size,
              size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else {
            cancelPendingAutoFit()
            currentVideoSize = nil
            didAutoFitInitialVideo = false
            return
        }
        currentVideoSize = size
        attemptInitialAutoFitIfNeeded()
    }

    public func apply(_ preset: VisionWindowPreset, currentSize: CGSize? = nil, videoSize: CGSize? = nil) {
        cancelPendingAutoFit()
        guard let scene = windowScene else { return }
        let effectiveCurrent = currentSize ?? resolvedSceneSize(for: scene)
        let effectiveVideo = videoSize ?? currentVideoSize
        let target = preset.targetSize(current: effectiveCurrent, videoSize: effectiveVideo)
        requestSize(target, on: scene)
    }

    private func cancelPendingAutoFit() {
        autoFitGeneration &+= 1
        pendingAutoFitWorkItem?.cancel()
        pendingAutoFitWorkItem = nil
    }

    private func attemptInitialAutoFitIfNeeded() {
        guard !didAutoFitInitialVideo,
              let scene = windowScene,
              let videoSize = currentVideoSize else {
            return
        }
        if #available(visionOS 26.0, *), scene.effectiveGeometry.isInteractivelyResizing {
            return
        }
        didAutoFitInitialVideo = true
        let current = resolvedSceneSize(for: scene)
        let target = VisionWindowPreset.fitToVideo.targetSize(current: current, videoSize: videoSize)
        guard abs(target.width - current.width) > 1 || abs(target.height - current.height) > 1 else {
            return
        }
        cancelPendingAutoFit()
        let generation = autoFitGeneration
        // Defer past the current SwiftUI update/layout pass, matching macOS WindowAspectRatioSetter.
        let workItem = DispatchWorkItem { [weak self, weak scene] in
            MainActor.assumeIsolated {
                guard let self,
                      let scene,
                      self.autoFitGeneration == generation,
                      self.windowScene === scene,
                      self.currentVideoSize != nil else {
                    return
                }
                self.pendingAutoFitWorkItem = nil
                if #available(visionOS 26.0, *), scene.effectiveGeometry.isInteractivelyResizing {
                    return
                }
                self.requestSize(target, on: scene)
            }
        }
        pendingAutoFitWorkItem = workItem
        DispatchQueue.main.async(execute: workItem)
    }

    private func requestSize(_ target: CGSize, on scene: UIWindowScene) {
        guard target.width.isFinite, target.height.isFinite, target.width > 0, target.height > 0 else { return }
        let preferences = UIWindowScene.GeometryPreferences.Vision(
            size: target,
            minimumSize: VisionWindowPreset.minimumWindowSize,
            maximumSize: VisionWindowPreset.maximumWindowSize,
            resizingRestrictions: .freeform
        )
        scene.requestGeometryUpdate(preferences) { _ in }
    }

    private func resolvedSceneSize(for scene: UIWindowScene) -> CGSize {
        if #available(visionOS 26.0, *) {
            let boundsSize = scene.effectiveGeometry.coordinateSpace.bounds.size
            if boundsSize.width.isFinite, boundsSize.height.isFinite, boundsSize.width > 0, boundsSize.height > 0 {
                return boundsSize
            }
        }
        if let window = scene.keyWindow ?? scene.windows.first {
            let boundsSize = window.bounds.size
            if boundsSize.width.isFinite, boundsSize.height.isFinite, boundsSize.width > 0, boundsSize.height > 0 {
                return boundsSize
            }
        }
        return VisionWindowPreset.defaultFallbackSize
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
