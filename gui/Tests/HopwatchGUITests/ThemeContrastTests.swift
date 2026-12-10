import Testing
@testable import HopwatchGUI

@Suite("ThemeContrastTests")
struct ThemeContrastTests {

    @Test("dark mode maintains a distinct 3-tier surface elevation hierarchy")
    func darkElevationHierarchy() {
        #expect(Theme.Contrast.darkElevationHierarchyIsDistinct())
    }

    @Test("all light and dark foreground/background token pairs meet WCAG AA (>= 4.5:1)")
    func wcagAAContrastRatios() {
        let checks = Theme.Contrast.auditTokenContrast()
        #expect(!checks.isEmpty)
        for check in checks {
            #expect(
                check.passed,
                "\(check.label) contrast ratio \(String(format: "%.2f", check.ratio)):1 < \(check.minimum):1"
            )
        }
    }
}
