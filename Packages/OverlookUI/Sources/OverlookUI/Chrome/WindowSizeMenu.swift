#if os(macOS)
import AppKit
import Observation
import SwiftUI

/// One entry of Window → Window Size.
///
/// Sizes are relative to the video resolution: at 1× one video pixel maps to one backing
/// pixel of the window's display. They only change the local window size; the remote
/// resolution is never touched.
struct WindowSizePreset: Identifiable, Equatable {
    static let scales: [CGFloat] = [0.25, 0.5, 0.75, 1, 1.5, 2]

    /// Smallest video area offered, in points. Smaller presets are disabled.
    static let minimumVideoAreaSize = NSSize(width: 160, height: 90)

    let scale: CGFloat
    /// Size of the video area in backing pixels of the window's display.
    let pixelSize: NSSize
    /// Size of the video area in points. The window chrome comes on top.
    let pointSize: NSSize
    let isEnabled: Bool
    /// The window's video area currently has this size.
    let isCurrent: Bool

    var id: CGFloat { scale }

    var title: String {
        let factor = scale == 1 ? "1× (1:1 pixels)" : String(format: "%g×", Double(scale))
        return "\(factor) — \(Int(pixelSize.width)) × \(Int(pixelSize.height))"
    }
}

/// Computes and applies the Window → Window Size presets for one window.
///
/// The presets are recomputed whenever something they depend on changes: the video
/// resolution, the window size, the window's display (backing scale, visible frame) and
/// full screen. The menu is unavailable without a video size and while in full screen.
@MainActor
@Observable
final class WindowSizeController {
    private(set) var presets: [WindowSizePreset] = []

    var isAvailable: Bool {
        !presets.isEmpty
    }

    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var videoSize: CGSize?
    @ObservationIgnored private var notificationTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var kvoObservations: [NSKeyValueObservation] = []
    @ObservationIgnored private var refreshScheduled = false

    isolated deinit {
        removeObservers()
    }

    private func removeObservers() {
        let center = NotificationCenter.default
        for token in notificationTokens {
            center.removeObserver(token)
        }
        notificationTokens.removeAll()
        kvoObservations.removeAll()
    }

    func attach(to window: NSWindow?) {
        guard window !== self.window else { return }
        self.window = window
        removeObservers()

        if let window {
            let center = NotificationCenter.default
            let refreshingNotifications: [Notification.Name] = [
                NSWindow.didResizeNotification,
                NSWindow.didChangeScreenNotification,
                NSWindow.didChangeBackingPropertiesNotification,
                NSWindow.willEnterFullScreenNotification,
                NSWindow.didEnterFullScreenNotification,
                NSWindow.willExitFullScreenNotification,
                NSWindow.didExitFullScreenNotification,
            ]
            for name in refreshingNotifications {
                notificationTokens.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.scheduleRefresh() }
                })
            }

            // Chrome and minimum size changes alter the presets without resizing the window.
            func observe<Value>(_ keyPath: KeyPath<NSWindow, Value>) {
                kvoObservations.append(window.observe(keyPath, options: [.new]) { [weak self] _, _ in
                    if Thread.isMainThread {
                        MainActor.assumeIsolated { self?.scheduleRefresh() }
                    } else {
                        Task { @MainActor [weak self] in self?.scheduleRefresh() }
                    }
                })
            }
            observe(\.styleMask)
            observe(\.titlebarAppearsTransparent)
            observe(\.minSize)
            observe(\.contentMinSize)

            // Display arrangement, resolution or Dock/menu bar changes alter the visible frame.
            notificationTokens.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            })
        }

        refresh()
    }

    func setVideoSize(_ size: CGSize?) {
        guard size != videoSize else { return }
        videoSize = size
        refresh()
    }

    /// Resizes the window so its video area matches the preset, keeping the top-left corner.
    func apply(scale: CGFloat) {
        refresh()
        guard let window,
              let preset = presets.first(where: { $0.scale == scale }),
              preset.isEnabled else { return }

        let frame = window.frame
        let videoArea = Self.videoAreaSize(of: window)
        let size = NSSize(
            width: preset.pointSize.width + frame.width - videoArea.width,
            height: preset.pointSize.height + frame.height - videoArea.height
        )
        let newFrame = NSRect(x: frame.minX, y: frame.maxY - size.height, width: size.width, height: size.height)

        // The size fits the visible frame; only move the window if it would stick out of it.
        window.setFrame(Self.frame(newFrame, keptOnScreenOf: window), display: true, animate: true)
    }

    /// Moves `frame` into the visible frame (without menu bar and Dock) of the window's
    /// display, shifting it only as far as needed. A frame larger than the visible frame keeps
    /// its top-left corner inside it.
    static func frame(_ frame: NSRect, keptOnScreenOf window: NSWindow) -> NSRect {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return frame }
        var result = frame
        result.origin.x = max(min(frame.minX, visible.maxX - frame.width), visible.minX)
        result.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        return result
    }

    private func scheduleRefresh() {
        if videoSize == nil && presets.isEmpty { return }
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.refresh()
        }
    }

    private func refresh() {
        let updated = computePresets()
        if updated != presets {
            presets = updated
        }
    }

    private func computePresets() -> [WindowSizePreset] {
        guard let window,
              let videoSize,
              videoSize.width > 0,
              videoSize.height > 0,
              window.styleMask.contains(.fullScreen) == false,
              let screen = window.screen ?? NSScreen.main else { return [] }

        let backingScale = screen.backingScaleFactor
        guard backingScale > 0 else { return [] }

        let frame = window.frame
        let videoArea = Self.videoAreaSize(of: window)
        let chrome = NSSize(width: frame.width - videoArea.width, height: frame.height - videoArea.height)

        // Disable sizes the window would refuse instead of letting AppKit clamp them.
        let contentArea = window.contentRect(forFrameRect: frame).size
        let minimumVideoArea = NSSize(
            width: max(
                WindowSizePreset.minimumVideoAreaSize.width,
                window.minSize.width - chrome.width,
                window.contentMinSize.width - (contentArea.width - videoArea.width)
            ),
            height: max(
                WindowSizePreset.minimumVideoAreaSize.height,
                window.minSize.height - chrome.height,
                window.contentMinSize.height - (contentArea.height - videoArea.height)
            )
        )
        let available = screen.visibleFrame.size

        return WindowSizePreset.scales.map { scale in
            let pixelSize = NSSize(
                width: (videoSize.width * scale).rounded(),
                height: (videoSize.height * scale).rounded()
            )
            let pointSize = NSSize(width: pixelSize.width / backingScale, height: pixelSize.height / backingScale)

            let fitsScreen = pointSize.width + chrome.width <= available.width
                && pointSize.height + chrome.height <= available.height
            let isLargeEnough = pointSize.width >= minimumVideoArea.width
                && pointSize.height >= minimumVideoArea.height
            let isCurrent = abs(videoArea.width - pointSize.width) <= 1
                && abs(videoArea.height - pointSize.height) <= 1

            return WindowSizePreset(
                scale: scale,
                pixelSize: pixelSize,
                pointSize: pointSize,
                isEnabled: fitsScreen && isLargeEnough,
                isCurrent: isCurrent
            )
        }
    }

    /// The part of the window used by the video. Normally the content layout rect, below the
    /// title bar and toolbar. When the content extends under a transparent title bar, as in a
    /// chrome-less window, the video uses the whole window.
    private static func videoAreaSize(of window: NSWindow) -> NSSize {
        let videoCoversTitleBar = window.styleMask.contains(.fullSizeContentView) && window.titlebarAppearsTransparent
        return videoCoversTitleBar ? window.frame.size : window.contentLayoutRect.size
    }
}

/// Observes the `NSWindow` that hosts this view and reports changes via `onChange`.
struct WindowObserver: NSViewRepresentable {
    var reportInitial: Bool = false
    let onChange: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = ObservingView(frame: .zero)
        view.onWindowChange = onChange
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let view = nsView as? ObservingView {
            view.onWindowChange = onChange
            if reportInitial, let window = view.window, view.lastReportedWindow !== window {
                view.lastReportedWindow = window
                onChange(window)
            }
        }
    }

    private final class ObservingView: NSView {
        var onWindowChange: ((NSWindow?) -> Void)?
        weak var lastReportedWindow: NSWindow?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            lastReportedWindow = window
            onWindowChange?(window)
        }
    }
}

/// Attaches a `WindowSizeController` to the window that hosts this view.
struct WindowSizeControllerAttacher: View {
    let controller: WindowSizeController

    var body: some View {
        WindowObserver { [weak controller] window in
            controller?.attach(to: window)
        }
    }
}

public struct WindowSizeCommands: Commands {
    @FocusedValue(WindowSizeController.self) private var controller: WindowSizeController?

    public init() {}

    public var body: some Commands {
        CommandGroup(after: .windowSize) {
            if let controller, controller.isAvailable {
                Menu("Window Size") {
                    ForEach(controller.presets) { preset in
                        Toggle(preset.title, isOn: Binding(
                            get: { preset.isCurrent },
                            set: { _ in controller.apply(scale: preset.scale) }
                        ))
                        .disabled(!preset.isEnabled)
                    }
                }
            } else {
                // Menus with a submenu ignore .disabled, so show a disabled plain item instead.
                Button("Window Size") {}
                    .disabled(true)
            }
        }
    }
}
#endif
