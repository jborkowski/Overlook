import OverlookFoundation
import Testing

@Suite
struct AppAppearanceTests {
    @Test func resolvesRawValuesAndMapsToGLKVMThemeMode() {
        #expect(AppAppearance.resolved(from: "system") == .system)
        #expect(AppAppearance.resolved(from: "light") == .light)
        #expect(AppAppearance.resolved(from: "dark") == .dark)
        #expect(AppAppearance.resolved(from: "unexpected") == .system)
        #expect(AppAppearance.resolved(from: "") == .system)

        #expect(AppAppearance.system.glkvmThemeMode(systemIsDark: false) == "0")
        #expect(AppAppearance.system.glkvmThemeMode(systemIsDark: true) == "1")
        #expect(AppAppearance.light.glkvmThemeMode(systemIsDark: false) == "0")
        #expect(AppAppearance.light.glkvmThemeMode(systemIsDark: true) == "0")
        #expect(AppAppearance.dark.glkvmThemeMode(systemIsDark: false) == "1")
        #expect(AppAppearance.dark.glkvmThemeMode(systemIsDark: true) == "1")
    }
}
