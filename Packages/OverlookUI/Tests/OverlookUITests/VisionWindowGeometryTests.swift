import Foundation
import Testing
@testable import OverlookUI

@MainActor
struct VisionWindowGeometryTests {
    private final class Scene: VisionWindowScene {
        var windowSize = CGSize(width: 1280, height: 760)
        var isResizingWindow = false
        var resizesUniformly = false
        var reject = false
        var ignore = false
        var requests: [CGSize] = []

        func resizeWindow(to size: CGSize, uniform: Bool, onError: @escaping @MainActor (Error) -> Void) {
            requests.append(size)
            if ignore { return }
            if reject {
                onError(CocoaError(.userCancelled))
                return
            }
            windowSize = size
            resizesUniformly = uniform
        }
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }

    @Test func fitWaitsForDragAndTracksNewVideoAtUserWidth() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = VisionWindowGeometryController(defaults: defaults)
        let scene = Scene()
        scene.isResizingWindow = true
        controller.updateVideoSize(CGSize(width: 1920, height: 1080))
        controller.attach(to: scene)
        controller.setActive(true)
        try await Task.sleep(for: .milliseconds(30))
        #expect(scene.requests.isEmpty)
        scene.windowSize = CGSize(width: 1600, height: 960)
        scene.isResizingWindow = false
        try await waitFor { scene.resizesUniformly }
        #expect(scene.windowSize == CGSize(width: 1600, height: 900))

        controller.updateVideoSize(CGSize(width: 1024, height: 768))
        try await waitFor { scene.windowSize == CGSize(width: 1600, height: 1200) }
        controller.isDynamic = false
        try await waitFor { !scene.resizesUniformly }
        #expect(!VisionWindowGeometryController(defaults: defaults).isDynamic)
        controller.updateVideoSize(CGSize(width: 1920, height: 1080))
        controller.apply(.large)
        try await waitFor { scene.windowSize == CGSize(width: 1920, height: 1080) }
        #expect(!scene.resizesUniformly)
    }

    @Test func latestPresetSurvivesAttachmentAndFailureCanBeRetried() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = VisionWindowGeometryController(defaults: defaults)
        let scene = Scene()
        scene.reject = true
        controller.setActive(true)
        controller.apply(.cinema)
        controller.attach(to: scene)
        controller.apply(.desktop)
        controller.updateVideoSize(CGSize(width: 1920, height: 1080))
        let desktop = CGSize(width: 1440, height: 810)
        try await waitFor { controller.failureMessage != nil }
        #expect(scene.requests == [desktop, desktop])
        #expect(controller.currentSize == CGSize(width: 1280, height: 760))
        scene.reject = false
        controller.apply(.desktop)
        try await waitFor { scene.windowSize == desktop }
        #expect(controller.failureMessage == nil)
    }

    @Test func dragRecoversSilentAutoFitRefusalAndSupersedesPreset() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = VisionWindowGeometryController(defaults: defaults)
        let scene = Scene()
        scene.ignore = true
        controller.attach(to: scene)
        controller.setActive(true)
        controller.updateVideoSize(CGSize(width: 1920, height: 1080))
        try await waitFor { controller.failureMessage != nil }
        #expect(controller.currentSize == scene.windowSize)

        scene.ignore = false
        scene.isResizingWindow = true
        scene.windowSize = CGSize(width: 1440, height: 960)
        controller.windowDidResize(to: scene.windowSize)
        scene.isResizingWindow = false
        try await waitFor { scene.resizesUniformly }
        #expect(scene.windowSize == CGSize(width: 1440, height: 810))
        #expect(controller.failureMessage == nil)

        controller.apply(.large)
        try await waitFor { scene.windowSize.width == 1920 }
        scene.isResizingWindow = true
        scene.windowSize = CGSize(width: 1600, height: 900)
        controller.windowDidResize(to: scene.windowSize)
        scene.isResizingWindow = false
        controller.updateVideoSize(CGSize(width: 1024, height: 768))
        try await waitFor { scene.windowSize == CGSize(width: 1600, height: 1200) }
        #expect(controller.failureMessage == nil)
    }
}
