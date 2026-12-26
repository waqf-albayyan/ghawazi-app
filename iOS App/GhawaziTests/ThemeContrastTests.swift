// Validate text and category colours against the light and dark Muscat surfaces.
// Warning icons and system-provided placeholders have separate accessibility checks.
import XCTest
@testable import Ghawazi
import UIKit

final class ThemeContrastTests: XCTestCase {

    // MARK: WCAG 2.x relative luminance / contrast ratio

    private func linearize(_ channel: CGFloat) -> Double {
        let c = Double(channel)
        return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
    }

    private func relativeLuminance(_ color: UIColor) -> Double {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
    }

    /// Flattens `fg` (which may be translucent) onto opaque `bg`, then returns the WCAG contrast ratio
    /// of the flattened color against `bg` — matching how translucent tokens actually render on screen.
    private func contrastRatio(_ fg: UIColor, on bg: UIColor) -> Double {
        var fr: CGFloat = 0, fg_: CGFloat = 0, fb: CGFloat = 0, fa: CGFloat = 0
        fg.getRed(&fr, green: &fg_, blue: &fb, alpha: &fa)
        var br: CGFloat = 0, bgc: CGFloat = 0, bb: CGFloat = 0, ba: CGFloat = 0
        bg.getRed(&br, green: &bgc, blue: &bb, alpha: &ba)
        let flattened = UIColor(
            red: fr * fa + br * (1 - fa),
            green: fg_ * fa + bgc * (1 - fa),
            blue: fb * fa + bb * (1 - fa),
            alpha: 1
        )
        let l1 = relativeLuminance(flattened)
        let l2 = relativeLuminance(bg)
        let lighter = max(l1, l2)
        let darker = min(l1, l2)
        return (lighter + 0.05) / (darker + 0.05)
    }

    private let textMinRatio = 4.5

    private func resolved(_ color: UIColor, style: UIUserInterfaceStyle) -> UIColor {
        color.resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
    }

    /// App-owned foreground tokens actually rendered as text (`.foregroundStyle`) across the app (grep:
    /// `ThemeTokens.semanticCredit`, `ThemeTokens.semanticDebit`, `ThemeTokens.warningText`) — the ones
    /// this app controls and this test can hold to AA. `semanticWarning` is deliberately NOT walked here
    /// (see file header) — it is icon/wash-only now, never text.
    private func appForegrounds() -> [(String, UIColor)] {
        [
            ("textPrimary", UIColor(ThemeTokens.textPrimary)),
            ("textSecondary", UIColor(ThemeTokens.textSecondary)),
            ("semanticCredit", UIColor(ThemeTokens.semanticCredit)),
            ("semanticDebit", UIColor(ThemeTokens.semanticDebit)),
            ("warningText", UIColor(ThemeTokens.warningText)),
        ]
    }

    private func backgrounds() -> [(String, UIColor)] {
        [
            ("backgroundPrimary", UIColor(ThemeTokens.backgroundPrimary)),
            ("backgroundSecondary", UIColor(ThemeTokens.backgroundSecondary)),
            ("surface", UIColor(ThemeTokens.surface)),
        ]
    }

    func testMuscatInkOnCategoryAndCommitmentSurfaces() {
        for mode in [UIUserInterfaceStyle.light, .dark] {
            for tone in MuscatTone.allCases {
                let background = resolved(UIColor(tone.fill), style: mode)
                for ink in [tone.ink, ThemeTokens.textPrimary, ThemeTokens.textSecondary] {
                    let foreground = resolved(UIColor(ink), style: mode)
                    XCTAssertGreaterThanOrEqual(contrastRatio(foreground, on: background), textMinRatio,
                                                "Insufficient contrast for \(tone) in \(mode)")
                }
            }
        }
    }

    private func assertTextContrast(style: UIUserInterfaceStyle, name: String) {
        var unexpected: [String] = []
        for (bgName, bg) in backgrounds() {
            let resolvedBg = resolved(bg, style: style)
            for (fgName, fg) in appForegrounds() {
                let resolvedFg = resolved(fg, style: style)
                let ratio = contrastRatio(resolvedFg, on: resolvedBg)
                let key = "\(name):\(fgName)-on-\(bgName)"
                if ratio < textMinRatio {
                    unexpected.append("\(key) = \(String(format: "%.2f", ratio)):1")
                }
            }
        }
        XCTAssertTrue(unexpected.isEmpty, "Fix text contrast below 4.5:1\n" + unexpected.joined(separator: "\n"))
    }

    func testLightSchemeHasNoNewContrastViolations() {
        assertTextContrast(style: .light, name: "light")
    }

    func testDarkSchemeHasNoNewContrastViolations() {
        assertTextContrast(style: .dark, name: "dark")
    }

    /// Check system form labels as well as both levels of the custom ink.
    func testLabelMeetsAAOnEveryBackground() {
        for style in [UIUserInterfaceStyle.light, .dark] {
            let label = resolved(UIColor.label, style: style)
            for (bgName, bg) in backgrounds() {
                let resolvedBg = resolved(bg, style: style)
                let ratio = contrastRatio(label, on: resolvedBg)
                XCTAssertGreaterThanOrEqual(
                    ratio, textMinRatio,
                    "label on \(bgName) (\(style)) = \(ratio), want >= \(textMinRatio)"
                )
            }
        }
    }
}
