import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS) || os(visionOS)
import UIKit
#endif
import OverlookFoundation
import OverlookDevice
import OverlookInput

/// Shows the running paste with a Cancel button. It appears after a short delay, so a short
/// paste that finishes quickly does not flash it.
struct PasteProgressIndicator: View {
    @Environment(InputManager.self) var inputManager
    @Environment(PowerProfile.self) var powerProfile
    let isCleanView: Bool
    var bottomClearance: CGFloat = 12

    @State private var isShown = false

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)

            if let progress = inputManager.pasteProgress {
                if isShown && !isCleanView {
                    HStack(spacing: 10) {
                        ProgressView(
                            value: Double(progress.typedCharacters),
                            total: Double(max(progress.totalCharacters, 1))
                        )
                        .frame(width: 120)

                        Text("Pasting \(progress.typedCharacters.formatted()) of \(progress.totalCharacters.formatted()) characters")
                            .font(.callout)
                            .monospacedDigit()

                        Button("Cancel") {
                            inputManager.cancelPaste()
                        }
                        .keyboardShortcut(.cancelAction)
                        .help("Stop typing the clipboard on the remote (Esc)")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(powerProfile.overlaySurface(.ultraThinMaterial))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .padding(.bottom, bottomClearance)
                    .transition(.opacity)
                } else {
                    // Keep Escape available for a menu paste without keyboard capture.
                    Button("Cancel") {
                        inputManager.cancelPaste()
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: inputManager.pasteProgress == nil) {
            isShown = false
            guard inputManager.pasteProgress != nil else { return }
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                isShown = true
            }
        }
    }
}

#if os(macOS)
struct WindowAspectRatioSetter: NSViewRepresentable {
    let videoSize: CGSize?
    @Binding var isCleanView: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let window = nsView.window else { return }

        if context.coordinator.didConfigureWindow == false {
            context.coordinator.didConfigureWindow = true
            let coordinator = context.coordinator
            DispatchQueue.main.async {
                window.titlebarAppearsTransparent = false
                window.styleMask.remove(.fullSizeContentView)
                coordinator.attach(to: window)
            }
        }

        context.coordinator.cleanViewBinding = $isCleanView
        if context.coordinator.isCleanViewApplied != isCleanView {
            let coordinator = context.coordinator
            let requested = isCleanView
            // Read the frame now: SwiftUI can still adjust the window size for this update
            // before the deferred change runs.
            let frame = window.frame
            DispatchQueue.main.async {
                if requested {
                    coordinator.enterCleanView(window: window, frameBeforeChange: frame)
                } else {
                    coordinator.exitCleanView(window: window, videoFrame: frame)
                }
                // Clean view is refused in full screen; keep the toggle in sync with the window.
                if coordinator.isCleanViewApplied != requested {
                    coordinator.cleanViewBinding?.wrappedValue = coordinator.isCleanViewApplied
                }
            }
        }

        guard let videoSize, videoSize.width > 0, videoSize.height > 0 else {
            if context.coordinator.lastAspect != nil {
                context.coordinator.lastAspect = nil
                context.coordinator.didInitialResizeForAspect = false
                context.coordinator.videoAspect = nil
            }
            return
        }

        let aspect = NSSize(width: videoSize.width, height: videoSize.height)
        if let last = context.coordinator.lastAspect {
            let dw = abs(last.width - aspect.width)
            let dh = abs(last.height - aspect.height)
            if dw < 1, dh < 1 {
                return
            }
        }

        context.coordinator.lastAspect = aspect
        context.coordinator.videoAspect = Double(aspect.width / aspect.height)

        if context.coordinator.didInitialResizeForAspect == false {
            context.coordinator.didInitialResizeForAspect = true

            let currentFrame = window.frame
            let currentLayout = context.coordinator.videoLayoutSize(of: window)
            let deltaH = currentFrame.size.height - currentLayout.height

            if currentLayout.width > 0 {
                let desiredLayoutHeight = currentLayout.width * (aspect.height / aspect.width)
                if desiredLayoutHeight.isFinite, desiredLayoutHeight > 0 {
                    var newFrame = currentFrame
                    newFrame.size.height = desiredLayoutHeight + deltaH
                    DispatchQueue.main.async {
                        window.setFrame(newFrame, display: true)
                    }
                }
            }
        }
    }

    @MainActor final class Coordinator: NSObject {
        var lastAspect: NSSize?
        var didInitialResizeForAspect: Bool = false
        var didConfigureWindow: Bool = false

        weak var window: NSWindow?
        nonisolated(unsafe) weak var forwardedDelegate: NSWindowDelegate?
        var videoAspect: Double?

        private var storedWindowedTitlebarAppearsTransparent: Bool?
        private var storedWindowedStyleMaskHadFullSizeContentView: Bool?
        private var storedWindowedTitleVisibility: NSWindow.TitleVisibility?
        private var storedWindowedToolbarIsVisible: Bool?

        /// Window state saved when entering clean view and restored when leaving it.
        private struct CleanViewRestoreState {
            /// Where the video sat inside the window frame with chrome, in window coordinates,
            /// and how much larger the frame was than the video area.
            let videoOrigin: NSPoint
            let chromeSize: NSSize
            let styleMaskHadFullSizeContentView: Bool
            let titlebarAppearsTransparent: Bool
            let titleVisibility: NSWindow.TitleVisibility
            let toolbarIsVisible: Bool?
            let hasShadow: Bool
            let isMovable: Bool
        }

        private var cleanViewRestoreState: CleanViewRestoreState?
        var cleanViewBinding: Binding<Bool>?

        var isCleanViewApplied: Bool {
            cleanViewRestoreState != nil
        }

        /// The window area used by the video. In clean view it includes the hidden title bar.
        func videoLayoutSize(of window: NSWindow) -> NSSize {
            isCleanViewApplied ? window.frame.size : window.contentLayoutRect.size
        }

        func attach(to window: NSWindow) {
            if self.window === window {
                return
            }

            self.window = window
            forwardedDelegate = window.delegate
            window.delegate = self

            if storedWindowedTitlebarAppearsTransparent == nil {
                storedWindowedTitlebarAppearsTransparent = window.titlebarAppearsTransparent
                storedWindowedStyleMaskHadFullSizeContentView = window.styleMask.contains(.fullSizeContentView)
                storedWindowedTitleVisibility = window.titleVisibility
                storedWindowedToolbarIsVisible = window.toolbar?.isVisible
            }
        }

        private func applyFullscreenChrome(window: NSWindow) {
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.styleMask.insert(.fullSizeContentView)
            window.toolbar?.isVisible = false
            window.titlebarSeparatorStyle = .none
        }

        private func restoreWindowedChrome(window: NSWindow) {
            if let stored = storedWindowedTitlebarAppearsTransparent {
                window.titlebarAppearsTransparent = stored
            }
            if let hadFullSize = storedWindowedStyleMaskHadFullSizeContentView {
                if hadFullSize {
                    window.styleMask.insert(.fullSizeContentView)
                } else {
                    window.styleMask.remove(.fullSizeContentView)
                }
            }
            if let stored = storedWindowedTitleVisibility {
                window.titleVisibility = stored
            }
            if let stored = storedWindowedToolbarIsVisible {
                window.toolbar?.isVisible = stored
            }
            window.titlebarSeparatorStyle = .automatic
        }

        /// Clean view hides all window chrome so only the video is visible: title bar, title,
        /// traffic lights, toolbar and shadow. The window keeps its title bar style bit so it
        /// can still become key, stays resizable by its edges, and keeps the video at the same
        /// place on screen. Only window properties change, so the stream and session are
        /// untouched. Leaving clean view restores the saved chrome around the video's current
        /// position and size.
        func enterCleanView(window: NSWindow, frameBeforeChange: NSRect) {
            guard cleanViewRestoreState == nil,
                  window.styleMask.contains(.fullScreen) == false else { return }

            let layout = window.contentLayoutRect
            let chromeSize = NSSize(
                width: window.frame.width - layout.width,
                height: window.frame.height - layout.height
            )
            let videoFrame = NSRect(
                x: frameBeforeChange.minX + layout.minX,
                y: frameBeforeChange.minY + layout.minY,
                width: frameBeforeChange.width - chromeSize.width,
                height: frameBeforeChange.height - chromeSize.height
            )

            cleanViewRestoreState = CleanViewRestoreState(
                videoOrigin: layout.origin,
                chromeSize: chromeSize,
                styleMaskHadFullSizeContentView: window.styleMask.contains(.fullSizeContentView),
                titlebarAppearsTransparent: window.titlebarAppearsTransparent,
                titleVisibility: window.titleVisibility,
                toolbarIsVisible: window.toolbar?.isVisible,
                hasShadow: window.hasShadow,
                isMovable: window.isMovable
            )

            window.toolbar?.isVisible = false
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.styleMask.insert(.fullSizeContentView)
            window.titlebarSeparatorStyle = .none
            setStandardWindowButtonsHidden(true, window: window)
            window.hasShadow = false
            // The hidden title bar still moves the window when dragged, even where the video
            // view lies on top of it. Drags there must go to the remote instead.
            window.isMovable = false
            window.setFrame(videoFrame, display: true)
        }

        /// Restores the chrome. With a `videoFrame` (the clean window's frame), the chrome is
        /// added around it so the video keeps its place and size, mirroring how entering works.
        func exitCleanView(window: NSWindow, videoFrame: NSRect?) {
            guard let state = cleanViewRestoreState else { return }
            cleanViewRestoreState = nil

            window.hasShadow = state.hasShadow
            window.isMovable = state.isMovable
            setStandardWindowButtonsHidden(false, window: window)
            if state.styleMaskHadFullSizeContentView == false {
                window.styleMask.remove(.fullSizeContentView)
            }
            window.titleVisibility = state.titleVisibility
            window.titlebarAppearsTransparent = state.titlebarAppearsTransparent
            window.titlebarSeparatorStyle = .automatic
            if let visible = state.toolbarIsVisible {
                window.toolbar?.isVisible = visible
            }
            guard let videoFrame else { return }

            var frame = NSRect(
                x: videoFrame.minX - state.videoOrigin.x,
                y: videoFrame.minY - state.videoOrigin.y,
                width: videoFrame.width + state.chromeSize.width,
                height: videoFrame.height + state.chromeSize.height
            )
            // Keep the returning title bar below the menu bar when the video touches the top.
            if let visible = window.screen?.visibleFrame, frame.maxY > visible.maxY {
                frame.origin.y = max(visible.maxY - frame.height, visible.minY)
            }
            window.setFrame(frame, display: true)
        }

        private func setStandardWindowButtonsHidden(_ hidden: Bool, window: NSWindow) {
            for type: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(type)?.isHidden = hidden
            }
        }

        private func adjustFrameToVideoAspect(window: NSWindow) {
            guard let aspect = videoAspect, aspect.isFinite, aspect > 0 else { return }

            let currentFrame = window.frame
            let currentLayout = videoLayoutSize(of: window)

            let deltaH = currentFrame.size.height - currentLayout.height

            guard currentLayout.width > 0 else { return }

            let desiredLayoutH = currentLayout.width / aspect
            guard desiredLayoutH.isFinite, desiredLayoutH > 0 else { return }

            var newFrame = currentFrame
            newFrame.size.height = desiredLayoutH + deltaH
            newFrame.origin.y += currentFrame.size.height - newFrame.size.height
            window.setFrame(newFrame, display: true, animate: false)
        }
    }
}

extension WindowAspectRatioSetter.Coordinator: NSWindowDelegate {
    override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) {
            return true
        }
        return forwardedDelegate?.responds(to: aSelector) ?? false
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        forwardedDelegate
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        guard let aspect = videoAspect else { return frameSize }

        let currentFrame = sender.frame.size
        let currentLayout = videoLayoutSize(of: sender)

        let deltaW = currentFrame.width - currentLayout.width
        let deltaH = currentFrame.height - currentLayout.height

        let proposedLayoutW = frameSize.width - deltaW
        let proposedLayoutH = frameSize.height - deltaH

        guard proposedLayoutW > 0, proposedLayoutH > 0 else { return frameSize }

        let dw = abs(frameSize.width - currentFrame.width)
        let dh = abs(frameSize.height - currentFrame.height)

        let constrained: NSSize
        if dw >= dh {
            let desiredLayoutH = proposedLayoutW / aspect
            constrained = NSSize(width: frameSize.width, height: desiredLayoutH + deltaH)
        } else {
            let desiredLayoutW = proposedLayoutH * aspect
            constrained = NSSize(width: desiredLayoutW + deltaW, height: frameSize.height)
        }

        if let forwardedDelegate,
           forwardedDelegate.responds(to: #selector(NSWindowDelegate.windowWillResize(_:to:))) {
            return forwardedDelegate.windowWillResize?(sender, to: constrained) ?? constrained
        }

        return constrained
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        // Full screen can still be requested from the View menu while in clean view. Bring the
        // chrome back first; macOS restores the window frame when full screen ends.
        if let window = notification.object as? NSWindow, isCleanViewApplied {
            exitCleanView(window: window, videoFrame: nil)
            cleanViewBinding?.wrappedValue = false
        }
        forwardedDelegate?.windowWillEnterFullScreen?(notification)
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else {
            forwardedDelegate?.windowDidEnterFullScreen?(notification)
            return
        }
        applyFullscreenChrome(window: window)
        forwardedDelegate?.windowDidEnterFullScreen?(notification)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else {
            forwardedDelegate?.windowDidExitFullScreen?(notification)
            return
        }
        restoreWindowedChrome(window: window)

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.adjustFrameToVideoAspect(window: window)
        }

        forwardedDelegate?.windowDidExitFullScreen?(notification)
    }
}

struct WindowTitleSetter: View {
    let title: String
    let isCleanView: Bool
    let compactTitle: Bool
    let isFullscreen: Bool
    @State private var last = LastApplied()

    var body: some View {
        WindowObserver(reportInitial: true) { apply(to: $0) }
            .onChange(of: title) { _, _ in apply(to: last.window) }
            .onChange(of: isCleanView) { _, _ in apply(to: last.window) }
            .onChange(of: compactTitle) { _, _ in apply(to: last.window) }
            .onChange(of: isFullscreen) { _, _ in apply(to: last.window) }
    }

    private func apply(to window: NSWindow?) {
        guard let window else { return }
        guard last.window !== window
            || last.title != title
            || last.isCleanView != isCleanView
            || last.compactTitle != compactTitle
            || last.isFullscreen != isFullscreen else { return }
        last.window = window
        last.title = title
        last.isCleanView = isCleanView
        last.compactTitle = compactTitle
        last.isFullscreen = isFullscreen
        DispatchQueue.main.async {
            if window.title != title { window.title = title }
            if !window.styleMask.contains(.fullScreen), !isCleanView {
                let visibility: NSWindow.TitleVisibility = compactTitle ? .hidden : .visible
                if window.titleVisibility != visibility { window.titleVisibility = visibility }
            }
        }
    }

    @MainActor private final class LastApplied {
        weak var window: NSWindow?
        var title: String?
        var isCleanView: Bool?
        var compactTitle: Bool?
        var isFullscreen: Bool?
    }
}
#endif

struct ConnectionSelector: View {
    @Environment(KVMDeviceManager.self) private var manager
    @State private var hoveredID: KVMDevice.ID?
    let onSelect: (KVMDevice) -> Void

    var body: some View {
        ViewThatFits(in: .vertical) {
            rows.fixedSize(horizontal: false, vertical: true)
            ScrollView { rows }
        }
        #if os(iOS) || os(visionOS)
        .frame(minWidth: 260, idealWidth: 300, maxWidth: 360)
        .frame(maxHeight: 420)
        .padding(10)
        #else
        .frame(width: 180)
        .frame(maxHeight: 360)
        .padding(6)
        #endif
        .disabled(manager.isStartingConnection)
    }

    private var rows: some View {
        let devices = manager.savedDevices
        return VStack(spacing: 0) {
            ForEach(devices) { device in
                if device.id != devices.first?.id { Divider() }
                let active = manager.connectedDevice?.matches(host: device.host, port: device.port) == true
                Button {
                    onSelect(device)
                } label: {
                    #if os(iOS) || os(visionOS)
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.displayName)
                                .fontWeight(active ? .semibold : .regular)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(device.connectionString)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 0)
                        if active {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                    #else
                    Text(device.displayName)
                        .fontWeight(active ? .semibold : .regular)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                    #endif
                }
                .buttonStyle(.plain)
                .background(.primary.opacity(hoveredID == device.id ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 6))
                .onHover { hoveredID = $0 ? device.id : nil }
                .accessibilityAddTraits(active ? .isSelected : [])
                .help(device.connectionString)
            }
        }
    }
}

extension PowerProfile {
    func overlaySurface(_ material: Material) -> AnyShapeStyle {
        #if os(iOS) || os(visionOS)
        let background = Color(uiColor: .systemBackground)
        #else
        let background = Color(nsColor: .windowBackgroundColor)
        #endif
        return reduceVisualEffects
            ? AnyShapeStyle(background.opacity(0.92))
            : AnyShapeStyle(material)
    }
}
