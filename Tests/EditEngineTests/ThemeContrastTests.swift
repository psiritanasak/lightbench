import AppKit
import XCTest
@testable import PhotoApp

/// Increase contrast: the normal greys stay EXACTLY as they were, and the high-contrast ones clear WCAG ratios against the panels.
/// (The system setting itself is not flipped here; `ContrastGrey.value(highContrast:)` is the pure choice and `prefersHighContrast` is the
/// only part that reads the system, so it MUST be checked live: NOT live-checked yet.)
final class ThemeContrastTests: XCTestCase {
    private func luminance(_ value: Double) -> Double { value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
    private func ratio(_ a: Double, _ b: Double) -> Double {
        let (hi, lo) = (max(luminance(a), luminance(b)), min(luminance(a), luminance(b)))
        return (hi + 0.05) / (lo + 0.05)
    }
    private func over(_ fg: (white: CGFloat, alpha: CGFloat), _ bg: Double) -> Double { Double(fg.white * fg.alpha) + bg * Double(1 - fg.alpha) }

    func testNormalGreysAreExactlyTheOldOnes() {
        let secondary = Theme.textSecondaryGrey.value(highContrast: false)
        XCTAssertEqual(Double(secondary.white), 0.62); XCTAssertEqual(Double(secondary.alpha), 1)
        let tertiary = Theme.textTertiaryGrey.value(highContrast: false)
        XCTAssertEqual(Double(tertiary.white), 0.45); XCTAssertEqual(Double(tertiary.alpha), 1)
        let hairline = Theme.hairlineGrey.value(highContrast: false)
        XCTAssertEqual(Double(hairline.white), 1); XCTAssertEqual(Double(hairline.alpha), 0.10, accuracy: 1e-9)
    }

    func testHighContrastTextClearsFourPointFiveOnPanelAndRaised() {
        for (name, grey) in [("secondary", Theme.textSecondaryGrey), ("tertiary", Theme.textTertiaryGrey)] {
            let high = grey.value(highContrast: true), usual = grey.value(highContrast: false)
            XCTAssertGreaterThanOrEqual(ratio(Double(high.white), 0.11), 4.5, "\(name) on panel")
            XCTAssertGreaterThanOrEqual(ratio(Double(high.white), 0.17), 4.5, "\(name) on raised")
            XCTAssertGreaterThan(high.white, usual.white, "\(name): high contrast is never dimmer")
        }
    }

    func testHighContrastHairlineClearsThreeToOneOnPanelAndRaised() {
        let high = Theme.hairlineGrey.value(highContrast: true)
        XCTAssertGreaterThanOrEqual(ratio(over(high, 0.11), 0.11), 3.0)
        XCTAssertGreaterThanOrEqual(ratio(over(high, 0.17), 0.17), 3.0)
    }

    func testTheSelectedOutlineStaysClearOfTheHairlineUnderHighContrast() {
        func gap(_ high: Bool) -> Double {
            // on-state outline over the armed fill (0.27) against the off-state hairline over the raised fill (0.17), as FlatButtonStyle draws them.
            over(Theme.selectedOutlineGrey.value(highContrast: high), 0.27) - over(Theme.hairlineGrey.value(highContrast: high), 0.17)
        }
        XCTAssertGreaterThanOrEqual(gap(true), gap(false), "Increase contrast must not make the selected state LESS distinct")
    }

    func testTheDynamicColourFollowsThePureChoice() throws {
        // With the system setting off (the normal case on a test machine) a plain dark appearance resolves the normal value.
        try XCTSkipIf(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast, "Increase contrast is on")
        let dark = try XCTUnwrap(NSAppearance(named: .darkAqua))
        var red = -1.0
        dark.performAsCurrentDrawingAppearance { red = Double(Theme.textTertiaryGrey.nsColor.usingColorSpace(.sRGB)?.redComponent ?? -1) }
        XCTAssertEqual(red, 0.45, accuracy: 0.002)
    }

    func testOnlyThePlannedTokensAreContrastAwareAndTheAccentIsUntouched() {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let theme = (try? String(contentsOf: root.appendingPathComponent("Sources/UI/Theme.swift"), encoding: .utf8)) ?? ""
        XCTAssertTrue(theme.contains("static let accent = Color(red: 0.004, green: 0.396, blue: 0.867)"))
        XCTAssertEqual(theme.components(separatedBy: "Grey = ContrastGrey(").count - 1, 4)
    }
}
