import Testing
@testable import OverlookUI

@Suite
struct SystemMetricsSettingsTests {
    @Test func systemMetricsPageHiddenByDefaultAndSearchableWhenFlaggedOn() {
        #expect(!SettingsPage.matching("", includeSystemMetrics: false).contains(.systemMetrics))
        #expect(!SettingsPage.matching("memory", includeSystemMetrics: false).contains(.systemMetrics))
        #expect(!SettingsPage.matching("energy", includeSystemMetrics: false).contains(.systemMetrics))

        #expect(SettingsPage.matching("", includeSystemMetrics: true).contains(.systemMetrics))
        #expect(SettingsPage.matching("memory", includeSystemMetrics: true) == [.systemMetrics])
        #expect(SettingsPage.matching("energy", includeSystemMetrics: true) == [.systemMetrics])
        #expect(SettingsPage.matching("cpu", includeSystemMetrics: true) == [.systemMetrics])
    }
}
